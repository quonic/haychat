package server

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import "pg"

// A new account in the place of an old one (protocol 62, migration 40, #467;
// database_replace_account.odin) against a real PostgreSQL when HAYCHAT_DATABASE_SQL_TEST=1
// (dev/live-proof.sh --all and --sql): what the new account gets and the old one loses, encrypted
// rooms, an admin's and a restricted account, every refusal, and an error in each step. Every
// change is asked about first, and the question must change nothing and say the same.

// The response is the caller's to free. Asked as a question first when it is a change.
@(private = "file")
replaceTestRun :: proc(
	conn: pg.Conn,
	actor, old, new: int,
	serverKey := common.IdentityPublicKeyBytes{},
) -> (
	response: common.DatabaseQueryResponse,
	result: common.DatabaseReplaceAccountResult,
) {
	request := common.DatabaseReplaceAccountRequest {
		actorUserId             = actor,
		oldUserId               = old,
		newUserId               = new,
		serverIdentityPublicKey = serverKey,
	}
	before, logged := databaseHierarchyTestFingerprint(conn), databaseHierarchyTestLogCount(conn)
	question := databaseExecuteRequest(conn, request)
	defer IPC__database_query_response_deinit(question)
	asked, askedOK := question.result.(common.DatabaseReplaceAccountResult)
	assert(question.success && askedOK, fmt.tprintf("expected an answer: %s", question.message))
	assert(
		databaseHierarchyTestFingerprint(conn) == before &&
		databaseHierarchyTestLogCount(conn) == logged,
		"expected the question to change nothing",
	)
	request.confirmed = true
	response = databaseExecuteRequest(conn, request)
	ok: bool
	result, ok = response.result.(common.DatabaseReplaceAccountResult)
	assert(response.success && ok, fmt.tprintf("expected the change: %s", response.message))
	assert(result.outcome == asked.outcome, "expected the question to be refused like the change")
	if result.outcome != .Applied {
		assert(
			databaseHierarchyTestFingerprint(conn) == before &&
			databaseHierarchyTestLogCount(conn) == logged,
			fmt.tprintf("expected %v to change nothing", result.outcome),
		)
		return
	}
	assert(!asked.answer.confirmed && result.answer.confirmed, "expected the answers to tell")
	same := asked.answer
	same.confirmed = true
	assert(
		fmt.tprint(same) == fmt.tprint(result.answer),
		fmt.tprintf("expected the question's answer %v, got %v", same, result.answer),
	)
	return
}

// "name|locked|banned|reason|restricted|roles|rooms" of an account, in the temp allocator.
@(private = "file")
replaceTestAccount :: proc(conn: pg.Conn, userID: int) -> string {
	return databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"SELECT concat_ws('|', u.nickname, u.nickname_locked, u.banned_at IS NOT NULL, " +
			"u.ban_reason, u.restricted, COALESCE((SELECT string_agg(r.name, ',' " +
			"ORDER BY r.name) FROM user_server_roles h JOIN server_roles r ON r.id = h.role_id " +
			"WHERE h.user_id = u.id), ''), COALESCE((SELECT string_agg(r.name, ',' " +
			"ORDER BY r.name) FROM room_members m JOIN rooms r ON r.id = m.room_id " +
			"WHERE m.user_id = u.id), '')) FROM users u WHERE u.id = %d",
			userID,
		),
	)
}

@(private = "file")
replaceTestExpectAccount :: proc(conn: pg.Conn, userID: int, expected: string) {
	got := replaceTestAccount(conn, userID)
	assert(got == expected, fmt.tprintf("expected account %q, got %q", expected, got))
}

// A room with members. access is common.RoomAccess's number.
@(private = "file")
replaceTestRoom :: proc(conn: pg.Conn, name: string, access: int, members: ..int) -> int {
	room := databaseHierarchyTestID(
		conn,
		fmt.tprintf(
			"INSERT INTO rooms (name, description, access) VALUES ('%s', '', %d) " +
			"RETURNING id::text",
			name,
			access,
		),
	)
	for member in members {
		databaseHierarchyTestExec(
			conn,
			fmt.tprintf(
				"INSERT INTO room_members (room_id, user_id) VALUES (%d, %d)",
				room,
				member,
			),
		)
	}
	return room
}

// The newest entry of the log.
@(private = "file")
replaceTestEntry :: proc(conn: pg.Conn) -> string {
	return databaseAdminTestValue(
		conn,
		"SELECT concat_ws('|', action, actor_user_id, actor_name, target_user_id, target_name, " +
		"new_name, new_user_id, new_user_name, roles_added, rooms_added, permissions_before, " +
		"permissions_after, name_locked, rooms_failed) FROM moderation_log " +
		"ORDER BY id DESC LIMIT 1",
	)
}

@(test)
testReplaceAccountAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "replace")
	helpers := databaseHierarchyTestRole(conn, "helpers", {.KickMembers})
	readers := databaseHierarchyTestRole(conn, "readers")
	writers := databaseHierarchyTestRole(conn, "writers", {.CreateInvites})
	admin := databaseHierarchyTestUser(conn, "rita")
	databaseAdminTestGrant(conn, admin)
	old := databaseHierarchyTestUser(conn, "bob", helpers, readers)
	new := databaseHierarchyTestUser(conn, "bob2", readers, writers)
	other := databaseHierarchyTestUser(conn, "carol")
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf("UPDATE users SET nickname_locked = true WHERE id = %d", old),
	)
	hall := replaceTestRoom(conn, "hall", 1, admin, old, new, other)
	games := replaceTestRoom(conn, "games", 2, old, other)
	replaceTestRoom(conn, "own", 3, new)
	desk := replaceTestRoom(conn, "desk", 4, old)
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"INSERT INTO room_access_roles (room_id, role_id) VALUES (%d, %d)",
			desk,
			helpers,
		),
	)
	posted := databaseExecuteRequest(conn, databaseTestPlainRoomPost(hall, old, "hi"))
	defer IPC__database_query_response_deinit(posted)
	assert(posted.success, fmt.tprintf("expected the message: %s", posted.message))

	response, result := replaceTestRun(conn, admin, old, new)
	defer IPC__database_query_response_deinit(response)
	assert(result.outcome == .Applied, fmt.tprintf("expected the change, got %v", result.outcome))
	answer := result.answer
	assert(
		answer.oldUserId == old &&
		answer.newUserId == new &&
		answer.name == "bob" &&
		answer.oldName == "bob (old)" &&
		slice.equal(answer.roleIds[:], []int{helpers}) &&
		!answer.becomesAdmin &&
		!answer.isRestricted &&
		!answer.restrictedChanged &&
		answer.roomsAdded == 2 &&
		len(answer.encryptedRooms) == 0,
		fmt.tprintf("expected helpers and two rooms, got %v", answer),
	)
	replaceTestExpectAccount(
		conn,
		old,
		"bob (old)|t|t|You have a new account on this server|f|helpers,readers|desk,games,hall",
	)
	replaceTestExpectAccount(conn, new, "bob|t|f||f|helpers,readers,writers|desk,games,hall,own")
	replaceTestExpectAccount(conn, other, "carol|f|f||f||games,hall")
	assert(
		databaseHierarchyTestID(
			conn,
			fmt.tprintf("SELECT sender_user_id::text FROM chat_messages WHERE room_id = %d", hall),
		) == old,
		"expected the old messages to stay with the old account",
	)

	// For the router: both accounts as they are now, the old one first, and who is in the rooms.
	accounts := result.changes.accounts
	assert(
		len(accounts) == 2 &&
		accounts[0].account.user.id == old &&
		accounts[0].account.user.isBanned &&
		accounts[0].banReason == common.REPLACED_ACCOUNT_BAN_REASON &&
		accounts[1].account.user.id == new &&
		accounts[1].account.user.nickname == "bob" &&
		accounts[1].account.permissions == {.KickMembers, .CreateInvites},
		fmt.tprintf("expected both accounts, got %v", accounts),
	)
	changes := result.changes.membershipChanges
	assert(
		len(changes) == 2 &&
		changes[0].roomId == games &&
		changes[0].userId == new &&
		changes[0].joined &&
		slice.equal(changes[0].memberUserIDs[:], []int{old, new, other}) &&
		changes[1].roomId == desk,
		fmt.tprintf("expected games and desk, got %v", changes),
	)

	kick, invites := 0, 0
	kick = int(common.serverPermissionsMask({.KickMembers, .CreateInvites}))
	invites = int(common.serverPermissionsMask({.CreateInvites}))
	entry := fmt.tprintf("16|%d|rita|%d|bob|bob (old)|%d|bob2|helpers|2|%d|%d|t|", admin, old, new,
		invites, kick)
	assert(
		replaceTestEntry(conn) == entry && databaseHierarchyTestLogCount(conn) == 1,
		fmt.tprintf("expected one entry %q, got %q", entry, replaceTestEntry(conn)),
	)
	// The one entry is about both, and who banned the old account is in the list of bans.
	for about in ([]int{old, new}) {
		page := databaseExecuteRequest(
			conn,
			common.DatabaseModerationRequest {
				action = .Log,
				actorUserId = admin,
				filter = {targetUserId = about},
			},
		)
		defer IPC__database_query_response_deinit(page)
		log := page.result.(common.DatabaseModerationResult)
		assert(
			len(log.entries) == 1 &&
			log.entries[0].action == .ReplaceAccount &&
			log.entries[0].newUserId == new &&
			log.entries[0].newUserName == "bob2" &&
			log.entries[0].roomsAdded == 2 &&
			common.moderationLogFilterMatches({targetUserId = about}, log.entries[0]),
			fmt.tprintf("expected the entry about %d, got %v", about, log.entries),
		)
	}
	bans := databaseExecuteRequest(
		conn,
		common.DatabaseModerationRequest{action = .Bans, actorUserId = admin},
	)
	defer IPC__database_query_response_deinit(bans)
	banned := bans.result.(common.DatabaseModerationResult)
	assert(
		len(banned.bans) == 1 && banned.bans[0].bannedByName == "rita",
		fmt.tprintf("expected rita's ban, got %v", banned.bans),
	)

	// Another computer lost: the next old name is free, and the banned old account stays as it is.
	third := databaseHierarchyTestUser(conn, "bob3")
	again, second := replaceTestRun(conn, admin, new, third)
	defer IPC__database_query_response_deinit(again)
	assert(
		second.outcome == .Applied && second.answer.oldName == "bob (old 2)",
		fmt.tprintf("expected bob (old 2), got %v", second.answer),
	)
	replaceTestExpectAccount(
		conn,
		third,
		"bob|t|f||f|helpers,readers,writers|desk,games,hall,own",
	)
	// An account that was banned before its owner came back keeps its time.
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"UPDATE users SET banned_at = '2026-01-01', ban_reason = 'x' WHERE id = %d",
			other,
		),
	)
	fourth := databaseHierarchyTestUser(conn, "carol2")
	late, lateResult := replaceTestRun(conn, admin, other, fourth)
	defer IPC__database_query_response_deinit(late)
	assert(lateResult.outcome == .Applied, "expected a banned account to be replaced")
	assert(
		databaseAdminTestValue(
			conn,
			fmt.tprintf(
				"SELECT (banned_at = '2026-01-01')::text || ban_reason FROM users WHERE id = %d",
				other,
			),
		) ==
		"true" + common.REPLACED_ACCOUNT_BAN_REASON,
		"expected the ban's time kept and its reason replaced",
	)
}

// An account has one new account while it is banned: whatever became of the ban's reason, the next
// one goes in the place of that one. After an unban it can have another.
@(test)
testReplaceAccountOnceAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "replace_once")
	admin := databaseHierarchyTestUser(conn, "rita")
	databaseAdminTestGrant(conn, admin)
	old := databaseHierarchyTestUser(conn, "bob")
	first := databaseHierarchyTestUser(conn, "bob2")
	second := databaseHierarchyTestUser(conn, "bob3")
	{
		response, result := replaceTestRun(conn, admin, old, first)
		defer IPC__database_query_response_deinit(response)
		assert(
			result.outcome == .Applied && !result.answer.wasBanned,
			fmt.tprintf("expected the change, got %v", result),
		)
	}
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf("UPDATE users SET ban_reason = 'spam' WHERE id = %d", old),
	)
	{
		response, result := replaceTestRun(conn, admin, old, second)
		defer IPC__database_query_response_deinit(response)
		assert(
			result.outcome == .AlreadyReplaced && result.answer.name == "bob",
			fmt.tprintf("expected the other new account named, got %v", result),
		)
	}
	// Unbanned, and banned for something else since.
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"UPDATE users SET banned_at = CURRENT_TIMESTAMP + interval '1 s' WHERE id = %d",
			old,
		),
	)
	{
		response, result := replaceTestRun(conn, admin, old, second)
		defer IPC__database_query_response_deinit(response)
		assert(
			result.outcome == .Applied && result.answer.wasBanned,
			fmt.tprintf("expected another new account after an unban, got %v", result),
		)
	}
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf("UPDATE users SET banned_at = NULL WHERE id = %d", old),
	)
	third := databaseHierarchyTestUser(conn, "bob4")
	response, result := replaceTestRun(conn, admin, old, third)
	defer IPC__database_query_response_deinit(response)
	assert(
		result.outcome == .Applied && !result.answer.wasBanned,
		fmt.tprintf("expected another new account of an unbanned one, got %v", result),
	)
}

// The codes of the old account that still work are counted and left as they are.
@(test)
testReplaceAccountInviteCodesAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "replace_codes")
	admin := databaseHierarchyTestUser(conn, "rita")
	databaseAdminTestGrant(conn, admin)
	old := databaseHierarchyTestUser(conn, "bob")
	new := databaseHierarchyTestUser(conn, "bob2")
	invited := replaceTestRoom(conn, "games", 3, admin)
	public := replaceTestRoom(conn, "hall", 1, admin)
	code :: proc(conn: pg.Conn, creator: int, columns, values: string) {
		_, _ = registrationTestCode(
			conn,
			fmt.tprintf("created_by_user_id, %s", columns),
			fmt.tprintf("%d, %s", creator, values),
		)
	}
	code(conn, old, "max_uses, uses", "2, 1")
	code(conn, old, "expires_at", "CURRENT_TIMESTAMP + interval '1 day'")
	code(conn, old, "restricted, room_id", fmt.tprintf("true, %d", invited))
	// None of these lets anybody in, or it is somebody else's.
	code(conn, old, "max_uses, uses", "2, 2")
	code(conn, old, "expires_at", "CURRENT_TIMESTAMP - interval '1 day'")
	code(conn, old, "revoked_at", "CURRENT_TIMESTAMP")
	code(conn, old, "restricted, room_id", fmt.tprintf("true, %d", public))
	code(conn, new, "max_uses", "2")
	response, result := replaceTestRun(conn, admin, old, new)
	defer IPC__database_query_response_deinit(response)
	assert(
		result.outcome == .Applied && result.answer.inviteCodes == 3,
		fmt.tprintf("expected three codes that work, got %v", result),
	)
	assert(
		databaseAdminTestValue(conn, "SELECT count(*) FROM invites WHERE revoked_at IS NULL") ==
		"7",
		"expected no code revoked",
	)
}

@(test)
testReplaceAdminAndRestrictedAccountsAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "replace_admin")
	admin := databaseHierarchyTestUser(conn, "rita")
	databaseAdminTestGrant(conn, admin)
	replaceTestRoom(conn, "hall", 1, admin)
	adminRole := databaseHierarchyTestID(
		conn,
		"SELECT id::text FROM server_roles WHERE name = 'admin'",
	)
	vault := replaceTestRoom(conn, "vault", 4, admin)
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"INSERT INTO room_access_roles (room_id, role_id) VALUES (%d, %d)",
			vault,
			adminRole,
		),
	)
	restrict :: proc(conn: pg.Conn, userID: int) {
		databaseHierarchyTestExec(
			conn,
			fmt.tprintf("UPDATE users SET restricted = true WHERE id = %d", userID),
		)
	}

	// Another admin lost their computer: the new account is an admin, also when it was restricted.
	lost := databaseHierarchyTestUser(conn, "tom")
	databaseAdminTestGrant(conn, lost)
	found := databaseHierarchyTestUser(conn, "tom2")
	restrict(conn, found)
	{
		response, result := replaceTestRun(conn, admin, lost, found)
		defer IPC__database_query_response_deinit(response)
		assert(
			result.outcome == .Applied &&
			result.answer.becomesAdmin &&
			len(result.answer.roleIds) == 0 &&
			result.answer.restrictedChanged &&
			!result.answer.isRestricted,
			fmt.tprintf("expected a new admin, got %v", result.answer),
		)
		// The public room since it is not restricted any more, and the admins' one by its role.
		assert(
			result.answer.roomsAdded == 2 &&
			len(result.changes.accounts[1].account.addedRoomIDs) == 1,
			fmt.tprintf("expected the hall and the vault, got %v", result),
		)
		replaceTestExpectAccount(
			conn,
			lost,
			"tom (old)|f|t|You have a new account on this server|f||",
		)
		replaceTestExpectAccount(conn, found, "tom|f|f||f|admin|hall,vault")
		assert(
			strings.contains(replaceTestEntry(conn), "|admin|2|0|-1|"),
			fmt.tprintf("expected the admin role in the entry, got %s", replaceTestEntry(conn)),
		)
	}

	// The only admin lost theirs: an operator made the new account an admin
	// (deploy/sql/make-admin.sql), which now puts itself in the place of the old one.
	{
		databaseHierarchyTestExec(
			conn,
			fmt.tprintf("DELETE FROM user_server_roles WHERE user_id = %d", found),
		)
		mine := databaseHierarchyTestUser(conn, "rita2")
		databaseAdminTestGrant(conn, mine)
		response, result := replaceTestRun(conn, mine, admin, mine)
		defer IPC__database_query_response_deinit(response)
		assert(
			result.outcome == .Applied && !result.answer.becomesAdmin,
			fmt.tprintf("expected an admin's own new account, got %v", result),
		)
		replaceTestExpectAccount(conn, mine, "rita|f|f||f|admin|hall,vault")
		assert(
			databaseAdminTestValue(
				conn,
				"SELECT string_agg(user_id::text, ',') FROM user_server_roles h " +
				"JOIN server_roles r ON r.id = h.role_id WHERE r.builtin",
			) ==
			fmt.tprint(mine),
			"expected one admin, the new account",
		)
		admin = mine
	}

	// A restricted account's new one is restricted, and one of an unrestricted account is not.
	quiet := databaseHierarchyTestUser(conn, "quiet")
	restrict(conn, quiet)
	replaceTestRoom(conn, "corner", 3, quiet)
	quietNew := databaseHierarchyTestUser(conn, "quiet2")
	response, result := replaceTestRun(conn, admin, quiet, quietNew)
	defer IPC__database_query_response_deinit(response)
	assert(
		result.outcome == .Applied &&
		result.answer.isRestricted &&
		result.answer.restrictedChanged &&
		len(result.changes.accounts[1].account.addedRoomIDs) == 0,
		fmt.tprintf("expected a restricted account, got %v", result.answer),
	)
	replaceTestExpectAccount(conn, quietNew, "quiet|f|f||t||corner")
}

@(test)
testReplaceAccountRefusalsAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "replace_refusals")
	// Every permission that a role can hold, and the highest rank after the admins.
	everything := databaseHierarchyTestRole(
		conn,
		"everything",
		common.SERVER_PERMISSIONS_ASSIGNABLE,
	)
	admin := databaseHierarchyTestUser(conn, "rita")
	databaseAdminTestGrant(conn, admin)
	bannedAdmin := databaseHierarchyTestUser(conn, "mallory")
	databaseAdminTestGrant(conn, bannedAdmin)
	moderator := databaseHierarchyTestUser(conn, "mod", everything)
	old := databaseHierarchyTestUser(conn, "bob")
	new := databaseHierarchyTestUser(conn, "bob2")
	banned := databaseHierarchyTestUser(conn, "trudy")
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"UPDATE users SET banned_at = CURRENT_TIMESTAMP WHERE id IN (%d, %d)",
			banned,
			bannedAdmin,
		),
	)
	nobody := banned + 1000
	rows := [?]struct {
		actor, old, new: int,
		outcome:         common.DatabaseAdminOutcome,
		what:            string,
	} {
		{moderator, old, new, .NotAdmin, "a role with every permission"},
		{moderator, old, moderator, .NotAdmin, "a moderator who wants the place"},
		{new, old, new, .NotAdmin, "the new account itself"},
		{bannedAdmin, old, new, .NotAdmin, "a banned admin"},
		{nobody, old, new, .NotAdmin, "no account"},
		{admin, old, old, .SameAccount, "one account twice"},
		{admin, nobody, new, .UnknownUser, "an unknown old account"},
		{admin, old, nobody, .UnknownUser, "an unknown new account"},
		{admin, nobody, nobody + 1, .UnknownUser, "two unknown accounts"},
		{moderator, nobody, nobody + 1, .NotAdmin, "two unknown accounts, by no admin"},
		{nobody, nobody + 1, nobody + 2, .NotAdmin, "three unknown accounts"},
		{admin, admin, new, .SelfTarget, "the only admin's own account"},
		{admin, old, banned, .BannedTarget, "a banned new account"},
	}
	for row in rows {
		response, result := replaceTestRun(conn, row.actor, row.old, row.new)
		defer IPC__database_query_response_deinit(response)
		assert(
			result.outcome == row.outcome,
			fmt.tprintf("%s: expected %v, got %v", row.what, row.outcome, result.outcome),
		)
	}
	assert(databaseHierarchyTestLogCount(conn) == 0, "expected no entry of a refusal")

	// Every name of the old account's that there could be is somebody's.
	databaseHierarchyTestExec(
		conn,
		"INSERT INTO users (nickname) SELECT 'BOB (old' || CASE WHEN n = 1 THEN '' " +
		"ELSE ' ' || n END || ')' FROM generate_series(1, 99) n",
	)
	response, result := replaceTestRun(conn, admin, old, new)
	defer IPC__database_query_response_deinit(response)
	assert(
		result.outcome == .NicknameTaken,
		fmt.tprintf("expected no free name, got %v", result.outcome),
	)
}

// An error in any step leaves everything as it was, the ban and its entry too.
@(test)
testReplaceAccountErrorsChangeNothingAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "replace_errors")
	_, serverKey, serverKeyOK := common.generateIdentityKeyPair()
	assert(serverKeyOK, "expected a server key")
	helpers := databaseHierarchyTestRole(conn, "helpers", {.KickMembers})
	admin := roomLogTestAccount(conn, "rita")
	databaseAdminTestGrant(conn, admin.userID)
	old := roomLogTestAccount(conn, "bob")
	databaseAdminTestGrant(conn, old.userID)
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf("INSERT INTO user_server_roles VALUES (%d, %d)", old.userID, helpers),
	)
	new := roomLogTestAccount(conn, "bob2")
	replaceTestRoom(conn, "games", 2, old.userID)
	head := roomLogTestBanRoom(conn, serverKey, admin, "sealed", {old})
	databaseHierarchyTestExec(
		conn,
		"CREATE FUNCTION replace_test_fail() RETURNS trigger LANGUAGE plpgsql AS " +
		"$$ BEGIN RAISE EXCEPTION 'no'; END $$",
	)
	before := databaseHierarchyTestFingerprint(conn)
	// What each step writes last: the log, the ban, the sealed room, the roles and the lost admin
	// role, the new name, the rooms, and the log again.
	for trigger in ([]string {
			"INSERT ON moderation_log",
			"UPDATE OF banned_at ON users",
			"INSERT ON user_server_roles",
			"DELETE ON user_server_roles",
			"UPDATE OF nickname_locked ON users",
			"INSERT ON room_members",
			"UPDATE OF roles_added ON moderation_log",
		}) {
		databaseHierarchyTestExec(conn, "SAVEPOINT replace_test")
		databaseHierarchyTestExec(
			conn,
			fmt.tprintf(
				"CREATE TRIGGER replace_test BEFORE %s FOR EACH ROW " +
				"EXECUTE FUNCTION replace_test_fail()",
				trigger,
			),
		)
		response := databaseExecuteRequest(
			conn,
			common.DatabaseReplaceAccountRequest {
				actorUserId = admin.userID,
				oldUserId = old.userID,
				newUserId = new.userID,
				confirmed = true,
				serverIdentityPublicKey = serverKey,
			},
		)
		defer IPC__database_query_response_deinit(response)
		assert(
			!response.success && response.result == nil,
			fmt.tprintf("%s: expected an error, got %v", trigger, response),
		)
		assert(
			databaseHierarchyTestFingerprint(conn) == before &&
			databaseHierarchyTestLogCount(conn) == 0 &&
			roomLogTestMembers(conn, head.roomID) ==
				roomLogTestIDs({admin.userID, old.userID}),
			fmt.tprintf("%s: expected nothing changed", trigger),
		)
		databaseHierarchyTestExec(conn, "ROLLBACK TO SAVEPOINT replace_test")
	}
}

// The old account leaves its encrypted rooms as after any ban, nobody joins one, and the answer
// says who can let the new account in.
@(test)
testReplaceAccountEncryptedRoomsAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "replace_sealed")
	_, serverKey, serverKeyOK := common.generateIdentityKeyPair()
	assert(serverKeyOK, "expected a server key")
	admin := roomLogTestAccount(conn, "rita")
	databaseAdminTestGrant(conn, admin.userID)
	alice := roomLogTestAccount(conn, "alice")
	databaseAdminTestGrant(conn, alice.userID)
	old := roomLogTestAccount(conn, "bob")
	new := roomLogTestAccount(conn, "bob2")
	hers := roomLogTestBanRoom(conn, serverKey, alice, "a hers", {old})
	mine := roomLogTestBanRoom(conn, serverKey, admin, "b mine", {old})
	already := roomLogTestBanRoom(conn, serverKey, alice, "c already", {old, new})
	damaged := roomLogTestBanRoom(conn, serverKey, alice, "d damaged", {old})
	roomLogTestDamage(conn, &damaged, new)
	// The old account alone manages this one, made when it was an admin, so nobody can let anybody
	// in any more.
	databaseAdminTestGrant(conn, old.userID)
	alone := roomLogTestBanRoom(conn, serverKey, old, "e alone", nil)
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf("DELETE FROM user_server_roles WHERE user_id = %d", old.userID),
	)

	response, result := replaceTestRun(conn, admin.userID, old.userID, new.userID, serverKey)
	defer IPC__database_query_response_deinit(response)
	assert(result.outcome == .Applied, fmt.tprintf("expected the change, got %v", result.outcome))
	expected := [?]common.AdminReplacedAccountRoom {
		{roomId = hers.roomID, name = "a hers"},
		{roomId = mine.roomID, name = "b mine", youCanAdd = true},
		{roomId = damaged.roomID, name = "d damaged"},
		{roomId = alone.roomID, name = "e alone"},
	}
	managers := [?]string {
		fmt.tprint(alice.userID),
		fmt.tprint(admin.userID),
		fmt.tprint(alice.userID),
		"",
	}
	rooms := result.answer.encryptedRooms
	assert(len(rooms) == len(expected), fmt.tprintf("expected four rooms, got %v", rooms))
	for room, index in rooms {
		assert(
			room.roomId == expected[index].roomId &&
			room.name == expected[index].name &&
			room.youCanAdd == expected[index].youCanAdd &&
			!room.membersCanAdd &&
			roomLogTestIDs(room.managerIds[:]) == managers[index],
			fmt.tprintf("expected %v by %s, got %v", expected[index], managers[index], room),
		)
	}
	for head in ([]RoomLogTestHead{hers, mine}) {
		members := roomLogTestMembers(conn, head.roomID)
		assert(
			!strings.contains(members, fmt.tprint(old.userID)) &&
			!strings.contains(members, fmt.tprint(new.userID)),
			fmt.tprintf("expected neither account in room %d, got %s", head.roomID, members),
		)
	}
	assert(
		roomLogTestMembers(conn, already.roomID) ==
		roomLogTestIDs({alice.userID, new.userID}),
		"expected the new account to stay where it was",
	)
	// The damaged room still lists the old account, and the one entry says so.
	assert(
		roomLogTestIDs(result.answer.failedRoomIds[:]) == fmt.tprint(damaged.roomID) &&
		strings.has_suffix(replaceTestEntry(conn), "|d damaged") &&
		databaseHierarchyTestLogCount(conn) == 1,
		fmt.tprintf("expected the damaged room reported, got %v", result.answer.failedRoomIds),
	)
	assert(
		result.answer.roomsAdded == 0 &&
		len(result.changes.accounts[0].account.banRemovals) == 4 &&
		roomLogTestIDs(result.changes.accounts[0].account.failedRoomIDs[:]) ==
			fmt.tprint(damaged.roomID),
		fmt.tprintf("expected the removals for the router, got %v", result.changes.accounts[0]),
	)

	// An account that an admin banned before left its rooms then, so the answer says that.
	stolen := roomLogTestAccount(conn, "erin")
	found := roomLogTestAccount(conn, "erin2")
	_ = roomLogTestBanRoom(conn, serverKey, alice, "f stolen", {stolen})
	ban := databaseExecuteRequest(
		conn,
		common.DatabaseAdminUserRequest {
			action = .Ban,
			actorUserId = admin.userID,
			targetUserId = stolen.userID,
			banned = true,
			serverIdentityPublicKey = serverKey,
		},
	)
	defer IPC__database_query_response_deinit(ban)
	assert(ban.success, fmt.tprintf("expected the ban: %s", ban.message))
	late, lateResult := replaceTestRun(conn, admin.userID, stolen.userID, found.userID, serverKey)
	defer IPC__database_query_response_deinit(late)
	assert(
		lateResult.outcome == .Applied &&
		lateResult.answer.wasBanned &&
		len(lateResult.answer.encryptedRooms) == 0 &&
		!result.answer.wasBanned,
		fmt.tprintf("expected to hear of the ban from before, got %v", lateResult.answer),
	)
}

@(test)
testNewAccountsListAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "new_accounts")
	admin := databaseHierarchyTestUser(conn, "rita")
	databaseAdminTestGrant(conn, admin)
	everything := databaseHierarchyTestRole(
		conn,
		"everything",
		common.SERVER_PERMISSIONS_ASSIGNABLE,
	)
	moderator := databaseHierarchyTestUser(conn, "mod", everything)
	last := databaseHierarchyTestUser(conn, "bob2")
	// From before the migration.
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf("UPDATE users SET created_at = NULL WHERE id = %d", moderator),
	)
	list :: proc(conn: pg.Conn, actor: int) -> (ids: string, permitted: bool, hasMore: bool) {
		response := databaseExecuteRequest(
			conn,
			common.DatabaseModerationRequest{action = .NewAccounts, actorUserId = actor},
		)
		defer IPC__database_query_response_deinit(response)
		result, ok := response.result.(common.DatabaseModerationResult)
		assert(response.success && ok, fmt.tprintf("expected the list: %s", response.message))
		found := make([]int, len(result.newAccounts), context.temp_allocator)
		for account, index in result.newAccounts {
			assert(len(account.createdAt) >= len("2027-01-02 10:00:00"), "expected a time")
			found[index] = account.userId
		}
		return roomLogTestIDs(found), result.permitted, result.hasMore
	}
	ids, permitted, _ := list(conn, admin)
	assert(
		permitted && ids == fmt.tprintf("%d,%d", last, admin),
		fmt.tprintf("expected the two whose day is known, newest first, got %s", ids),
	)
	ids, permitted, _ = list(conn, moderator)
	assert(!permitted && ids == "", "expected the days for admins only")

	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"INSERT INTO users (nickname) SELECT 'many-' || n FROM generate_series(1, %d) n",
			common.ADMIN_NEW_ACCOUNTS_MAX,
		),
	)
	hasMore: bool
	ids, permitted, hasMore = list(conn, admin)
	assert(
		permitted &&
		hasMore &&
		strings.count(ids, ",") == common.ADMIN_NEW_ACCOUNTS_MAX - 1 &&
		!strings.has_suffix(ids, fmt.tprintf(",%d", last)),
		"expected only the newest accounts",
	)
}

@(test)
testOldAccountNames :: proc(t: ^testing.T) {
	rows := [?]struct {
		name:     string,
		number:   int,
		expected: string,
	} {
		{"bob", 1, "bob (old)"},
		{"bob", 2, "bob (old 2)"},
		{"bob", 99, "bob (old 99)"},
		// 32 bytes at most, without half a letter or a space at the cut.
		{"abcdefghijklmnopqrstuvwxyz012345", 1, "abcdefghijklmnopqrstuvwxyz (old)"},
		{"abcdefghijklmnopqrstuvwxy z12345", 1, "abcdefghijklmnopqrstuvwxy (old)"},
		{"abcdefghijklmnopqrstuvwxyé2345", 1, "abcdefghijklmnopqrstuvwxy (old)"},
		{"", 1, "account 7 (old)"},
		{"\u200b", 2, "account 7 (old 2)"},
	}
	for row in rows {
		got := oldAccountName(row.name, 7, row.number)
		testing.expectf(t, got == row.expected, "expected %q, got %q", row.expected, got)
		testing.expectf(
			t,
			common.nicknameIsValid(got) && utf8.valid_string(got),
			"expected a name that may be one: %q",
			got,
		)
	}
}
