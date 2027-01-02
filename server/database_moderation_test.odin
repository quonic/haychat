package server

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "pg"

// The moderation log and the bans (database_moderation.odin, protocol 47, #113): what each
// action writes, who may read it, and the pages.

@(test)
testModerationActionLiteralsMatchTheEnum :: proc(t: ^testing.T) {
	_ = t
	literals := [common.ModerationAction]string {
		.Unknown     = "0",
		.GrantAdmin  = DATABASE_MODERATION_GRANT_ADMIN_SQL,
		.RevokeAdmin = DATABASE_MODERATION_REVOKE_ADMIN_SQL,
		.Rename      = DATABASE_MODERATION_RENAME_SQL,
		.Kick        = DATABASE_MODERATION_KICK_SQL,
		.Ban         = DATABASE_MODERATION_BAN_SQL,
		.Unban       = DATABASE_MODERATION_UNBAN_SQL,
		.Restrict    = DATABASE_MODERATION_RESTRICT_SQL,
		.Unrestrict  = DATABASE_MODERATION_UNRESTRICT_SQL,
		.CreateRole  = DATABASE_MODERATION_CREATE_ROLE_SQL,
		.EditRole    = DATABASE_MODERATION_EDIT_ROLE_SQL,
		.DeleteRole  = DATABASE_MODERATION_DELETE_ROLE_SQL,
		.MoveRole    = DATABASE_MODERATION_MOVE_ROLE_SQL,
		.SetRoles    = DATABASE_MODERATION_SET_ROLES_SQL,
		.InviteRoles = DATABASE_MODERATION_INVITE_ROLES_SQL,
		.StopVideo   = DATABASE_MODERATION_STOP_VIDEO_SQL,
		.ReplaceAccount = DATABASE_MODERATION_REPLACE_ACCOUNT_SQL,
	}
	for literal, action in literals {
		assert(
			literal == fmt.tprintf("%d", int(action)),
			fmt.tprintf("expected %v to be %d in SQL, got %s", action, int(action), literal),
		)
	}
}

// Runs a read and moves what it owns to the temp allocator.
@(private = "file")
moderationLogTestRead :: proc(
	conn: pg.Conn,
	action: common.DatabaseModerationAction,
	actor: int,
	before := 0,
	limit := 0,
	filter := common.ModerationLogFilter{},
) -> common.DatabaseModerationResult {
	response := databaseExecuteRequest(
		conn,
		common.DatabaseModerationRequest {
			action = action,
			actorUserId = actor,
			beforeId = before,
			limit = limit,
			filter = filter,
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseModerationResult)
	assert(
		response.success && ok,
		fmt.tprintf("expected the %v read to run: %s", action, response.message),
	)
	moved := result
	moved.entries = make([dynamic]common.ModerationLogEntry, context.temp_allocator)
	for entry in result.entries {
		copy := entry
		for text in ([]^string {
				&copy.createdAt,
				&copy.actorName,
				&copy.targetName,
				&copy.roleName,
				&copy.newName,
				&copy.reason,
				&copy.rolesAdded,
				&copy.rolesRemoved,
				&copy.roomsFailed,
			}) {
			text^ = strings.clone(text^, context.temp_allocator)
		}
		append(&moved.entries, copy)
	}
	moved.bans = make([dynamic]common.AdminBan, context.temp_allocator)
	for ban in result.bans {
		copy := ban
		copy.reason = strings.clone(ban.reason, context.temp_allocator)
		copy.bannedAt = strings.clone(ban.bannedAt, context.temp_allocator)
		copy.bannedByName = strings.clone(ban.bannedByName, context.temp_allocator)
		append(&moved.bans, copy)
	}
	return moved
}

// The newest entry, which must be the only new one since the last call.
@(private = "file")
moderationLogTestNewest :: proc(
	conn: pg.Conn,
	admin: int,
	last: ^int,
	what: string,
) -> common.ModerationLogEntry {
	page := moderationLogTestRead(conn, .Log, admin, limit = 2)
	assert(page.permitted && len(page.entries) > 0, fmt.tprintf("%s: expected an entry", what))
	entry := page.entries[0]
	previous := len(page.entries) > 1 ? page.entries[1].id : 0
	assert(
		entry.id > last^ && previous == last^,
		fmt.tprintf("%s: expected one new entry after %d, got %v", what, last^, page.entries),
	)
	assert(
		common.moderationLogEntryIsValid(entry) && len(entry.createdAt) > 0,
		fmt.tprintf("%s: expected a valid entry, got %v", what, entry),
	)
	last^ = entry.id
	// What the caller compares: everything but the two that differ every time.
	entry.id = 0
	entry.createdAt = ""
	return entry
}

@(private = "file")
moderationLogTestQuiet :: proc(conn: pg.Conn, admin: int, last: int, what: string) {
	page := moderationLogTestRead(conn, .Log, admin, limit = 1)
	newest := len(page.entries) > 0 ? page.entries[0].id : 0
	assert(newest == last, fmt.tprintf("%s: expected no entry, got %v", what, page.entries))
}

@(test)
testModerationLogAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "moderation_log")
	modPermissions := common.ServerPermissions {
		.ManageRoles,
		.KickMembers,
		.BanMembers,
		.RenameMembers,
	}
	mods := databaseHierarchyTestRole(conn, "mods", modPermissions)
	admin := databaseHierarchyTestUser(conn, "log-admin", databaseRoleTestAdminRoleID(conn))
	mod := databaseHierarchyTestUser(conn, "log-mod", mods)
	bob := databaseHierarchyTestUser(conn, "log-bob")
	last := 0

	Expected :: struct {
		what:  string,
		user:  common.DatabaseAdminUserRequest,
		role:  common.DatabaseRoleRequest,
		entry: common.ModerationLogEntry, // Empty: nothing is logged
	}
	check :: proc(conn: pg.Conn, admin: int, last: ^int, expected: Expected) -> int {
		roleID := 0
		if expected.user.actorUserId > 0 {
			databaseAdminTestExpect(conn, expected.user, .Applied, expected.what)
		} else {
			result := databaseRoleTestExpect(conn, expected.role, .Applied, expected.what)
			roleID = result.role.id
		}
		if expected.entry.action == .Unknown {
			moderationLogTestQuiet(conn, admin, last^, expected.what)
			return roleID
		}
		got := moderationLogTestNewest(conn, admin, last, expected.what)
		wanted := expected.entry
		if wanted.roleId < 0 {
			wanted.roleId = roleID
		}
		assert(
			got == wanted,
			fmt.tprintf("%s: expected %v, got %v", expected.what, wanted, got),
		)
		return roleID
	}

	// Accounts, by the moderator and by an admin alike.
	byMod := common.ModerationLogEntry {
		actorUserId  = mod,
		actorName    = "log-mod",
		targetUserId = bob,
		targetName   = "log-bob",
	}
	byAdmin := byMod
	byAdmin.actorUserId = admin
	byAdmin.actorName = "log-admin"
	entry :: proc(
		base: common.ModerationLogEntry,
		action: common.ModerationAction,
		reason := "",
	) -> common.ModerationLogEntry {
		entry := base
		entry.action = action
		entry.reason = reason
		return entry
	}
	accounts := [?]Expected {
		{what = "a kick", user = {action = .Kick, actorUserId = mod, targetUserId = bob,
				reason = "spam"}, entry = entry(byMod, .Kick, "spam")},
		{what = "an admin's kick", user = {action = .Kick, actorUserId = admin,
				targetUserId = bob}, entry = entry(byAdmin, .Kick)},
		{what = "a video stop", user = {action = .StopVideo, actorUserId = mod,
				targetUserId = bob, reason = "not here"},
			entry = entry(byMod, .StopVideo, "not here")},
		{what = "another one, by an admin", user = {action = .StopVideo, actorUserId = admin,
				targetUserId = bob}, entry = entry(byAdmin, .StopVideo)},
		{what = "a ban", user = {action = .Ban, actorUserId = mod, targetUserId = bob,
				banned = true, reason = "more spam"}, entry = entry(byMod, .Ban, "more spam")},
		{what = "the same ban again", user = {action = .Ban, actorUserId = mod,
				targetUserId = bob, banned = true, reason = "more spam"},
			entry = entry(byMod, .Ban, "more spam")},
		{what = "an unban", user = {action = .Ban, actorUserId = admin, targetUserId = bob,
				reason = "a mistake"}, entry = entry(byAdmin, .Unban, "a mistake")},
		{what = "an unban of nobody", user = {action = .Ban, actorUserId = mod,
				targetUserId = bob, reason = "again"}},
		{what = "a restriction", user = {action = .SetRestricted, actorUserId = admin,
				targetUserId = bob, restricted = true}, entry = entry(byAdmin, .Restrict)},
		{what = "the same restriction", user = {action = .SetRestricted, actorUserId = admin,
				targetUserId = bob, restricted = true}},
		{what = "its end", user = {action = .SetRestricted, actorUserId = admin,
				targetUserId = bob}, entry = entry(byAdmin, .Unrestrict)},
	}
	for expected in accounts {
		check(conn, admin, &last, expected)
	}

	// Names as they were, and the lock.
	renamed := entry(byMod, .Rename)
	renamed.newName = "log-robert"
	renamed.nameLocked = true
	check(
		conn,
		admin,
		&last,
		{
			what = "a rename",
			user = {
				action = .Rename,
				actorUserId = mod,
				targetUserId = bob,
				nickname = "log-robert",
				locked = true,
			},
			entry = renamed,
		},
	)
	byMod.targetName = "log-robert"
	byAdmin.targetName = "log-robert"
	check(
		conn,
		admin,
		&last,
		{
			what = "an unlock",
			user = {action = .Rename, actorUserId = mod, targetUserId = bob},
			entry = entry(byMod, .Rename),
		},
	)
	check(
		conn,
		admin,
		&last,
		{
			what = "a rename to the same",
			user = {
				action = .Rename,
				actorUserId = mod,
				targetUserId = bob,
				nickname = "log-robert",
			},
		},
	)

	// Roles. A new role's ID comes from the answer (-1 here).
	roleBase := common.ModerationLogEntry {
		actorUserId = mod,
		actorName   = "log-mod",
		roleId      = -1,
	}
	created := roleBase
	created.action = .CreateRole
	created.roleName = "helpers"
	created.permissionsAfter = {.KickMembers}
	helpers := check(
		conn,
		admin,
		&last,
		{
			what = "a new role",
			role = {
				action = .Save,
				actorUserId = mod,
				name = "helpers",
				permissions = {.KickMembers},
			},
			entry = created,
		},
	)
	edited := roleBase
	edited.action = .EditRole
	edited.roleName = "helpers"
	edited.newName = "guards"
	edited.permissionsBefore = {.KickMembers}
	edited.permissionsAfter = {.KickMembers, .BanMembers}
	edit := common.DatabaseRoleRequest {
		action      = .Save,
		actorUserId = mod,
		roleId      = helpers,
		name        = "guards",
		permissions = {.KickMembers, .BanMembers},
	}
	check(conn, admin, &last, {what = "an edited role", role = edit, entry = edited})
	check(conn, admin, &last, {what = "the same edit", role = edit})
	edited.roleName = "guards"
	edited.newName = ""
	edited.permissionsBefore = {.KickMembers, .BanMembers}
	edited.permissionsAfter = {.BanMembers}
	edit.permissions = {.BanMembers}
	check(conn, admin, &last, {what = "only permissions", role = edit, entry = edited})
	check(
		conn,
		admin,
		&last,
		{
			what = "saving admin as it is",
			role = {
				action = .Save,
				actorUserId = admin,
				roleId = databaseRoleTestAdminRoleID(conn),
				name = "admin",
				permissions = common.SERVER_PERMISSIONS_ALL,
			},
		},
	)
	others := databaseHierarchyTestRole(conn, "others")
	moved := roleBase
	moved.action = .MoveRole
	moved.roleName = "guards"
	moved.placeBefore = 2
	moved.placeAfter = 3
	move := common.DatabaseRoleRequest {
		action      = .Move,
		actorUserId = mod,
		roleId      = helpers,
		belowRoleId = others,
	}
	check(conn, admin, &last, {what = "a moved role", role = move, entry = moved})
	check(conn, admin, &last, {what = "the same move", role = move})

	giveBoth := make([dynamic]int, context.temp_allocator)
	append(&giveBoth, helpers, others)
	given := entry(byMod, .SetRoles)
	given.permissionsAfter = {.BanMembers}
	given.rolesAdded = "others, guards"
	give := common.DatabaseRoleRequest {
		action       = .SetUserRoles,
		actorUserId  = mod,
		targetUserId = bob,
		roleIds      = giveBoth,
	}
	check(conn, admin, &last, {what = "two roles", role = give, entry = given})
	check(conn, admin, &last, {what = "the same two roles", role = give})
	keepOne := make([dynamic]int, context.temp_allocator)
	append(&keepOne, others)
	give.roleIds = keepOne
	taken := entry(byMod, .SetRoles)
	taken.permissionsBefore = {.BanMembers}
	taken.rolesRemoved = "guards"
	check(conn, admin, &last, {what = "one role less", role = give, entry = taken})

	deleted := roleBase
	deleted.action = .DeleteRole
	deleted.roleId = helpers
	deleted.roleName = "guards"
	deleted.permissionsBefore = {.BanMembers}
	check(
		conn,
		admin,
		&last,
		{
			what = "a deleted role",
			role = {action = .Delete, actorUserId = mod, roleId = helpers},
			entry = deleted,
		},
	)

	// admin given and taken.
	granted := entry(byAdmin, .GrantAdmin)
	granted.permissionsAfter = common.SERVER_PERMISSIONS_ALL
	grant := common.DatabaseAdminUserRequest {
		action       = .SetRole,
		actorUserId  = admin,
		targetUserId = bob,
		isAdmin      = true,
	}
	check(conn, admin, &last, {what = "admin given", user = grant, entry = granted})
	check(conn, admin, &last, {what = "admin given again", user = grant})
	revoked := entry(byAdmin, .RevokeAdmin)
	revoked.permissionsBefore = common.SERVER_PERMISSIONS_ALL
	grant.isAdmin = false
	check(conn, admin, &last, {what = "admin taken", user = grant, entry = revoked})

	// Entries outlive what they name: the accounts, the roles and the names of then.
	total := databaseHierarchyTestLogCount(conn)
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"UPDATE users SET nickname = 'log-renamed' WHERE id = %d; " +
			"DELETE FROM users WHERE id = %d; DELETE FROM server_roles WHERE NOT builtin",
			mod,
			bob,
		),
	)
	kept := moderationLogTestRead(conn, .Log, admin)
	assert(
		len(kept.entries) == total && !kept.hasMore,
		fmt.tprintf("expected all %d entries kept, got %d", total, len(kept.entries)),
	)
	first := kept.entries[len(kept.entries) - 1]
	assert(
		first.action == .Kick && first.actorName == "log-mod" && first.targetName == "log-bob",
		fmt.tprintf("expected the first kick as it was, got %v", first),
	)

	// Admins only, whatever else one may do.
	for reader in ([]int{mod, 99_999}) {
		refused := moderationLogTestRead(conn, .Log, reader)
		assert(
			!refused.permitted && len(refused.entries) == 0,
			fmt.tprintf("expected account %d refused, got %v", reader, refused),
		)
	}

	// Pages: newest first, by ID, no more than the most, and hasMore only while there is more.
	databaseHierarchyTestExec(
		conn,
		"TRUNCATE moderation_log; INSERT INTO moderation_log (action, target_user_id, " +
		"target_name, reason) SELECT 4, 1, 'someone', 'number ' || n " +
		"FROM generate_series(1, 120) n",
	)
	before, seen := 0, 0
	for page in 0 ..< 3 {
		read := moderationLogTestRead(conn, .Log, admin, before)
		wanted := page < 2 ? common.MODERATION_LOG_PAGE_MAX : 20
		assert(
			len(read.entries) == wanted && read.hasMore == (page < 2),
			fmt.tprintf("page %d: expected %d entries, got %d", page, wanted, len(read.entries)),
		)
		for item in read.entries {
			assert(
				item.reason == fmt.tprintf("number %d", 120 - seen) &&
				item.actorUserId == 0 &&
				item.actorName == "",
				fmt.tprintf("expected entry %d from the operator, got %v", 120 - seen, item),
			)
			seen += 1
			before = item.id
		}
	}
	end := moderationLogTestRead(conn, .Log, admin, before)
	assert(
		end.permitted && len(end.entries) == 0 && !end.hasMore,
		"expected nothing before the first entry",
	)
	// Never more than a page, whatever is asked for.
	assert(
		len(moderationLogTestRead(conn, .Log, admin, limit = 1000).entries) ==
		common.MODERATION_LOG_PAGE_MAX,
		"expected a page at most",
	)
}

// The DO block of a helper in deploy/sql, as the file has it, with the settings its psql line
// makes. It runs in the test's transaction.
@(private = "file")
moderationLogTestHelper :: proc(conn: pg.Conn, helper: string, settings: ..[2]string) {
	start := strings.index(helper, "DO $$")
	end := strings.last_index(helper, "$$;")
	assert(start >= 0 && end > start, "expected one DO block in the helper")
	for setting in settings {
		databaseAdminTestValue(
			conn,
			fmt.tprintf("SELECT set_config('haychat.%s', '%s', true)", setting[0], setting[1]),
		)
	}
	databaseHierarchyTestExec(conn, helper[start:end + 2])
}

// What an operator does with the helpers is in the log too, as nobody's: once, when something
// changed.
@(test)
testOperatorHelpersWriteTheModerationLogAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "moderation_helpers")
	helpers := databaseHierarchyTestRole(conn, "helpers", {.CreateInvites})
	alice := databaseHierarchyTestUser(conn, "op-alice", helpers)
	bob := databaseHierarchyTestUser(conn, "op-bob")
	last := 0

	MAKE_ADMIN :: #load("../deploy/sql/make-admin.sql", string)
	SET_RESTRICTED :: #load("../deploy/sql/set-restricted.sql", string)
	moderationLogTestHelper(conn, MAKE_ADMIN, {"owner", "op-alice"})
	granted := moderationLogTestNewest(conn, alice, &last, "make-admin.sql")
	assert(
		granted ==
		common.ModerationLogEntry {
				action = .GrantAdmin,
				targetUserId = alice,
				targetName = "op-alice",
				permissionsBefore = {.CreateInvites},
				permissionsAfter = common.SERVER_PERMISSIONS_ALL,
			},
		fmt.tprintf("expected the operator's grant, got %v", granted),
	)
	moderationLogTestHelper(conn, MAKE_ADMIN, {"owner", "op-alice"})
	moderationLogTestQuiet(conn, alice, last, "make-admin.sql again")

	for restricted in ([]bool{true, false}) {
		text := restricted ? "true" : "false"
		moderationLogTestHelper(
			conn,
			SET_RESTRICTED,
			{"account", "op-bob"},
			{"restricted", text},
		)
		entry := moderationLogTestNewest(conn, alice, &last, "set-restricted.sql")
		assert(
			entry ==
			common.ModerationLogEntry {
					action = restricted ? .Restrict : .Unrestrict,
					targetUserId = bob,
					targetName = "op-bob",
				},
			fmt.tprintf("expected the operator's change, got %v", entry),
		)
		moderationLogTestHelper(
			conn,
			SET_RESTRICTED,
			{"account", "op-bob"},
			{"restricted", text},
		)
		moderationLogTestQuiet(conn, alice, last, "set-restricted.sql again")
	}
}

@(test)
testBansListAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "bans_list")
	mods := databaseHierarchyTestRole(conn, "mods", {.BanMembers})
	kickers := databaseHierarchyTestRole(conn, "kickers", {.KickMembers, .RenameMembers})
	admin := databaseHierarchyTestUser(conn, "bans-admin", databaseRoleTestAdminRoleID(conn))
	mod := databaseHierarchyTestUser(conn, "bans-mod", mods)
	kicker := databaseHierarchyTestUser(conn, "bans-kicker", kickers)
	sqlBanned := databaseHierarchyTestUser(conn, "bans-sql")
	byMod := databaseHierarchyTestUser(conn, "bans-by-mod")
	hidden := databaseHierarchyTestUser(conn, "bans-hidden")

	empty := moderationLogTestRead(conn, .Bans, mod)
	assert(empty.permitted && len(empty.bans) == 0, "expected no bans yet")

	// The oldest ban was made in SQL, after an earlier one by an admin that was lifted: it names
	// nobody. The hidden account is a restricted one that shares no room with the moderator.
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"INSERT INTO moderation_log (action, created_at, actor_user_id, actor_name, " +
			"target_user_id, target_name, reason) VALUES (5, now() - interval '9 days', %d, " +
			"'bans-admin', %d, 'bans-sql', 'long ago'); " +
			"UPDATE users SET banned_at = now() - interval '3 days', ban_reason = 'by hand' " +
			"WHERE id = %d; UPDATE users SET restricted = true, " +
			"banned_at = now() - interval '2 days' WHERE id = %d",
			admin,
			sqlBanned,
			sqlBanned,
			hidden,
		),
	)
	databaseAdminTestExpect(
		conn,
		{
			action = .Ban,
			actorUserId = mod,
			targetUserId = byMod,
			banned = true,
			reason = "spam",
		},
		.Applied,
		"the moderator's ban",
	)
	// The name of then, as in the log.
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf("UPDATE users SET nickname = 'bans-new' WHERE id = %d", mod),
	)

	list := moderationLogTestRead(conn, .Bans, mod)
	assert(
		list.permitted &&
		!list.hasMore &&
		len(list.bans) == 2 &&
		list.bans[0].userId == byMod &&
		list.bans[0].reason == "spam" &&
		list.bans[0].bannedByUserId == mod &&
		list.bans[0].bannedByName == "bans-mod" &&
		len(list.bans[0].bannedAt) > 0 &&
		list.bans[1].userId == sqlBanned &&
		list.bans[1].reason == "by hand" &&
		list.bans[1].bannedByUserId == 0 &&
		list.bans[1].bannedByName == "",
		fmt.tprintf("expected the moderator's ban and the one by hand, got %v", list.bans),
	)
	// A second ban replaces the reason and who is named.
	databaseAdminTestExpect(
		conn,
		{
			action = .Ban,
			actorUserId = admin,
			targetUserId = byMod,
			banned = true,
			reason = "much spam",
		},
		.Applied,
		"the admin's ban on top",
	)
	all := moderationLogTestRead(conn, .Bans, admin)
	assert(
		len(all.bans) == 3 &&
		all.bans[0].userId == hidden &&
		all.bans[1].reason == "much spam" &&
		all.bans[1].bannedByUserId == admin,
		fmt.tprintf("expected an admin to see all three, got %v", all.bans),
	)

	limited := moderationLogTestRead(conn, .Bans, admin, limit = 2)
	assert(limited.hasMore && len(limited.bans) == 2, "expected the first two and more")
	rest := moderationLogTestRead(conn, .Bans, admin, before = byMod, limit = 2)
	assert(
		!rest.hasMore && len(rest.bans) == 1 && rest.bans[0].userId == sqlBanned,
		fmt.tprintf("expected the ban by hand after them, got %v", rest),
	)
	none := moderationLogTestRead(conn, .Bans, admin, before = sqlBanned)
	assert(none.permitted && !none.hasMore && len(none.bans) == 0, "expected nothing after it")

	for reader in ([]int{kicker, byMod}) {
		refused := moderationLogTestRead(conn, .Bans, reader)
		assert(
			!refused.permitted && len(refused.bans) == 0,
			fmt.tprintf("expected account %d refused, got %v", reader, refused),
		)
	}
}

// More bans than a page holds (#303): the pages have every one of them once, whatever is banned
// and unbanned between two of them.
@(test)
testBansBeyondOnePageAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "bans_pages")
	admin := databaseHierarchyTestUser(conn, "pages-admin", databaseRoleTestAdminRoleID(conn))
	BANNED :: 2 * common.ADMIN_BANS_PAGE_MAX + 7
	// The accounts' IDs and the times of their bans run against each other, and every tenth was
	// banned at the same moment.
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"INSERT INTO users (nickname, banned_at, ban_reason) SELECT 'pages-' || n, " +
			"now() - (n - n %% 10) * interval '1 minute', 'reason ' || n " +
			"FROM generate_series(1, %d) n ORDER BY n",
			BANNED,
		),
	)
	databaseHierarchyTestUser(conn, "pages-free")

	seen := make(map[int]bool, context.temp_allocator)
	before, pages := 0, 0
	for {
		page := moderationLogTestRead(conn, .Bans, admin, before = before)
		pages += 1
		assert(page.permitted, "expected an admin to read the bans")
		for ban in page.bans {
			assert(
				!seen[ban.userId] && (before == 0 || ban.userId < before),
				fmt.tprintf("expected account %d once, below %d", ban.userId, before),
			)
			seen[ban.userId] = true
			before = ban.userId
		}
		if !page.hasMore {
			break
		}
		assert(
			len(page.bans) == common.ADMIN_BANS_PAGE_MAX && pages < 5,
			fmt.tprintf("expected full pages, got %d bans on page %d", len(page.bans), pages),
		)
		if pages == 1 {
			// One that was listed is unbanned and banned again, now the newest ban of all.
			databaseHierarchyTestExec(
				conn,
				fmt.tprintf("UPDATE users SET banned_at = clock_timestamp() WHERE id = %d", before),
			)
		}
	}
	assert(
		pages == 3 && len(seen) == BANNED,
		fmt.tprintf("expected %d bans on 3 pages, got %d on %d", BANNED, len(seen), pages),
	)
}

// The log about one account, by one, and of what one did to the other (#303), in pages.
@(test)
testModerationLogOfOnePersonAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "moderation_log_person")
	mods := databaseHierarchyTestRole(conn, "mods", {.KickMembers, .RenameMembers})
	admin := databaseHierarchyTestUser(conn, "person-admin", databaseRoleTestAdminRoleID(conn))
	mod := databaseHierarchyTestUser(conn, "person-mod", mods)
	bob := databaseHierarchyTestUser(conn, "person-bob")
	eve := databaseHierarchyTestUser(conn, "person-eve")
	kick :: proc(conn: pg.Conn, actor, target: int, reason: string) {
		databaseAdminTestExpect(
			conn,
			{action = .Kick, actorUserId = actor, targetUserId = target, reason = reason},
			.Applied,
			reason,
		)
	}
	kick(conn, mod, bob, "1")
	kick(conn, mod, eve, "2")
	kick(conn, admin, bob, "3")
	kick(conn, admin, mod, "4")
	kick(conn, mod, bob, "5")
	// About a role, by the admin; and by an operator, who is nobody to filter for.
	databaseRoleTestExpect(
		conn,
		{action = .Save, actorUserId = admin, name = "person-role"},
		.Applied,
		"a role",
	)
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"INSERT INTO moderation_log (action, target_user_id, target_name, reason) " +
			"VALUES (4, %d, 'person-bob', '7')",
			bob,
		),
	)

	reasons :: proc(page: common.DatabaseModerationResult) -> string {
		list := make([dynamic]string, 0, context.temp_allocator)
		for entry in page.entries {
			append(&list, entry.action == .CreateRole ? "role" : entry.reason)
		}
		return strings.join(list[:], ",", context.temp_allocator)
	}
	Case :: struct {
		what:     string,
		filter:   common.ModerationLogFilter,
		expected: string,
	}
	for testCase in ([?]Case {
			{"everybody", {}, "7,role,5,4,3,2,1"},
			{"about bob", {targetUserId = bob}, "7,5,3,1"},
			{"by the moderator", {actorUserId = mod}, "5,2,1"},
			{"by the admin", {actorUserId = admin}, "role,4,3"},
			{"what the moderator did to bob", {targetUserId = bob, actorUserId = mod}, "5,1"},
			{"by bob", {actorUserId = bob}, ""},
			{"about nobody there is", {targetUserId = eve + 1000}, ""},
		}) {
		page := moderationLogTestRead(conn, .Log, admin, filter = testCase.filter)
		assert(
			page.permitted && !page.hasMore && reasons(page) == testCase.expected,
			fmt.tprintf("%s: expected %s, got %v", testCase.what, testCase.expected, page),
		)
	}
	// Pages of the filtered log: the cursor and hasMore count only what passes.
	filter := common.ModerationLogFilter{targetUserId = bob}
	first := moderationLogTestRead(conn, .Log, admin, limit = 3, filter = filter)
	assert(first.hasMore && reasons(first) == "7,5,3", fmt.tprintf("got %v", first))
	second := moderationLogTestRead(
		conn,
		.Log,
		admin,
		before = first.entries[2].id,
		limit = 3,
		filter = filter,
	)
	assert(!second.hasMore && reasons(second) == "1", fmt.tprintf("got %v", second))
	exact := moderationLogTestRead(conn, .Log, admin, limit = 4, filter = filter)
	assert(!exact.hasMore && len(exact.entries) == 4, "expected no page after the last entry")
	// The filter gives nobody else the log.
	for reader in ([?]int{mod, bob}) {
		refused := moderationLogTestRead(conn, .Log, reader, filter = {targetUserId = reader})
		assert(!refused.permitted && len(refused.entries) == 0, "expected only admins to read")
	}
}

// HAYCHAT_ADMIN_PUBLIC_KEY makes whoever holds it an admin by claiming an account without a key
// that holds the admin role. That is logged once, as nobody's doing; the sign-ins after it, a
// claimed account that is no admin's and an ordinary new account are not logged.
@(test)
testAdminKeyClaimIsLoggedAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "admin_key_claim")
	mods := databaseHierarchyTestRole(conn, "mods", {.KickMembers})
	seeded := databaseHierarchyTestUser(conn, "claim-admin", databaseRoleTestAdminRoleID(conn))
	databaseHierarchyTestUser(conn, "claim-mod", mods)
	databaseHierarchyTestUser(conn, "claim-plain")
	adminKey := databaseIdentityTestKey()

	signIn :: proc(
		conn: pg.Conn,
		nickname: string,
		key, adminKey: common.IdentityPublicKeyBytes,
	) -> int {
		response := databaseExecuteRequest(
			conn,
			common.DatabaseUserIdentityRequest {
				nickname = nickname,
				publicKey = key,
				deviceKey = common.DevicePublicKeyBytes(key),
				adminPublicKey = adminKey,
				hasAdminPublicKey = true,
			},
		)
		defer IPC__database_query_response_deinit(response)
		assert(response.success, fmt.tprintf("%s: %s", nickname, response.message))
		return response.result.(common.DatabaseUserIdentityResult).userId
	}
	last := 0
	// Somebody else's key claims nothing.
	assert(
		signIn(conn, "claim-admin", databaseIdentityTestKey(), adminKey) == 0,
		"expected the admin account refused to another key",
	)
	moderationLogTestQuiet(conn, seeded, last, "a refused claim")
	assert(
		signIn(conn, "claim-admin", adminKey, adminKey) == seeded,
		"expected the admin key to claim the account",
	)
	claimed := moderationLogTestNewest(conn, seeded, &last, "the claim")
	assert(
		claimed ==
		common.ModerationLogEntry {
				action = .GrantAdmin,
				targetUserId = seeded,
				targetName = "claim-admin",
				reason = DATABASE_ADMIN_KEY_CLAIM_REASON,
				permissionsAfter = common.SERVER_PERMISSIONS_ALL,
			},
		fmt.tprintf("expected the grant without an actor, got %v", claimed),
	)
	for nickname in ([?]string{"claim-admin", "claim-renamed", "claim-admin"}) {
		assert(
			signIn(conn, nickname, adminKey, adminKey) == seeded,
			"expected the same account at the next sign-in",
		)
		moderationLogTestQuiet(conn, seeded, last, "a later sign-in")
	}
	// Another admin key, the way an operator would replace a lost one, claims a moderator.
	otherKey := databaseIdentityTestKey()
	assert(signIn(conn, "claim-mod", otherKey, otherKey) > 0, "expected the moderator claimed")
	assert(
		signIn(conn, "claim-plain", databaseIdentityTestKey(), adminKey) > 0 &&
		signIn(conn, "claim-new", databaseIdentityTestKey(), adminKey) > 0,
		"expected the ordinary sign-ins to go through",
	)
	moderationLogTestQuiet(conn, seeded, last, "accounts that are no admins")
}
