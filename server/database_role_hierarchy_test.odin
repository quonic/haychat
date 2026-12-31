package server

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "pg"

// The role hierarchy (protocol 47, migration 25, #113) against a migrated schema of its own
// (HAYCHAT_DATABASE_SQL_TEST=1): who may act on which account, what a holder of ManageRoles may
// do to roles and to whom they may give them. What the actions leave in the moderation log is
// database_moderation_test.odin, and the search for an escalation in several steps
// database_role_escalation_test.odin.

// Every table row runs under a savepoint, so each starts from the same accounts and roles. A
// refusal must change nothing (the fingerprint) and log nothing; what applies logs one entry
// when it changed something, and a kick or a ban always does.

databaseHierarchyTestExec :: proc(conn: pg.Conn, query: string) {
	databaseDefaultRoomTestExec(conn, query, query)
}

databaseHierarchyTestID :: proc(conn: pg.Conn, query: string) -> int {
	value := databaseAdminTestValue(conn, query)
	id, ok := databaseParseTestInt(value)
	assert(ok, fmt.tprintf("expected an ID from %s, got %q", query, value))
	return id
}

// A role below every other one there is.
databaseHierarchyTestRole :: proc(
	conn: pg.Conn,
	name: string,
	permissions: common.ServerPermissions = {},
) -> int {
	return databaseHierarchyTestID(
		conn,
		fmt.tprintf(
			"INSERT INTO server_roles (name, permissions) VALUES ('%s', %d) RETURNING id::text",
			name,
			common.serverPermissionsMask(permissions),
		),
	)
}

databaseHierarchyTestUser :: proc(conn: pg.Conn, nickname: string, roles: ..int) -> int {
	user := databaseAdminTestUser(conn, nickname)
	for role in roles {
		databaseHierarchyTestExec(
			conn,
			fmt.tprintf(
				"INSERT INTO user_server_roles (user_id, role_id) VALUES (%d, %d)",
				user,
				role,
			),
		)
	}
	return user
}

// Everything the actions could change, but the log.
databaseHierarchyTestFingerprint :: proc(conn: pg.Conn) -> string {
	return databaseAdminTestValue(
		conn,
		"SELECT md5(" +
		"(SELECT string_agg(concat_ws('|', id, nickname, nickname_locked, banned_at, " +
		"ban_reason, restricted), ';' ORDER BY id) FROM users) || " +
		"(SELECT string_agg(concat_ws('|', id, name, permissions, position), ';' ORDER BY id) " +
		"FROM server_roles) || " +
		"(SELECT string_agg(user_id || '|' || role_id, ';' ORDER BY user_id, role_id) " +
		"FROM user_server_roles) || " +
		"COALESCE((SELECT string_agg(room_id || '|' || user_id, ';' ORDER BY room_id, user_id) " +
		"FROM room_members), ''))",
	)
}

databaseHierarchyTestLogCount :: proc(conn: pg.Conn) -> int {
	return databaseHierarchyTestID(conn, "SELECT count(*)::text FROM moderation_log")
}

// Runs one row of a table under a savepoint and checks what it did against its outcome.
@(private = "file")
hierarchyTestRow :: proc(
	conn: pg.Conn,
	what: string,
	expected: common.DatabaseAdminOutcome,
	run: proc(conn: pg.Conn, data: rawptr) -> (common.DatabaseAdminOutcome, bool),
	data: rawptr,
	alwaysLogged := false,
) {
	databaseHierarchyTestExec(conn, "SAVEPOINT hierarchy_row")
	before := databaseHierarchyTestFingerprint(conn)
	logged := databaseHierarchyTestLogCount(conn)
	outcome, changed := run(conn, data)
	assert(outcome == expected, fmt.tprintf("%s: expected %v, got %v", what, expected, outcome))
	after := databaseHierarchyTestFingerprint(conn)
	assert(
		(before != after) == changed,
		fmt.tprintf("%s: expected the tables to follow changed = %v", what, changed),
	)
	assert(outcome == .Applied || !changed, fmt.tprintf("%s: a refusal changed something", what))
	entries := databaseHierarchyTestLogCount(conn) - logged
	wanted := changed || (alwaysLogged && outcome == .Applied) ? 1 : 0
	assert(
		entries == wanted,
		fmt.tprintf("%s: expected %d log entries, got %d", what, wanted, entries),
	)
	databaseHierarchyTestExec(conn, "ROLLBACK TO SAVEPOINT hierarchy_row")
}

@(test)
testRoleHierarchyOnAccountsAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "hierarchy_accounts")

	// Highest first. elders rank high and may do nothing.
	elders := databaseHierarchyTestRole(conn, "elders")
	mods := databaseHierarchyTestRole(conn, "mods", {.KickMembers, .BanMembers, .RenameMembers})
	kickers := databaseHierarchyTestRole(conn, "kickers", {.KickMembers})
	keepers := databaseHierarchyTestRole(conn, "keepers", {.ManageRoles, .ManageRooms})
	regulars := databaseHierarchyTestRole(conn, "regulars")

	admin := databaseHierarchyTestUser(conn, "hier-admin", databaseRoleTestAdminRoleID(conn))
	// An admin's other roles say nothing about their rank.
	lowAdmin := databaseHierarchyTestUser(
		conn,
		"hier-low-admin",
		databaseRoleTestAdminRoleID(conn),
		regulars,
	)
	elder := databaseHierarchyTestUser(conn, "hier-elder", elders)
	mod := databaseHierarchyTestUser(conn, "hier-mod", mods)
	otherMod := databaseHierarchyTestUser(conn, "hier-other-mod", mods)
	// The rank comes from the highest role and the permissions from all of them.
	regularMod := databaseHierarchyTestUser(conn, "hier-regular-mod", regulars, mods)
	elderKicker := databaseHierarchyTestUser(conn, "hier-elder-kicker", kickers, elders)
	kicker := databaseHierarchyTestUser(conn, "hier-kicker", kickers)
	keeper := databaseHierarchyTestUser(conn, "hier-keeper", keepers)
	regular := databaseHierarchyTestUser(conn, "hier-regular", regulars)
	plain := databaseHierarchyTestUser(conn, "hier-plain")
	otherPlain := databaseHierarchyTestUser(conn, "hier-other-plain")
	banned := databaseHierarchyTestUser(conn, "hier-banned", regulars)
	bannedMod := databaseHierarchyTestUser(conn, "hier-banned-mod", mods)
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"UPDATE users SET banned_at = now() - interval '1 day', ban_reason = 'before' " +
			"WHERE id IN (%d, %d)",
			banned,
			bannedMod,
		),
	)
	// Restricted accounts exist only for those who share a room with them (D17).
	hidden := databaseHierarchyTestUser(conn, "hier-hidden")
	guest := databaseHierarchyTestUser(conn, "hier-guest")
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"UPDATE users SET restricted = true WHERE id IN (%d, %d); " +
			"INSERT INTO rooms (name, access) VALUES ('hier-room', 2); " +
			"INSERT INTO room_members (room_id, user_id) " +
			"SELECT r.id, u.id FROM rooms r, users u WHERE u.id IN (%d, %d)",
			hidden,
			guest,
			guest,
			mod,
		),
	)
	unknown := hidden + 1000

	Row :: struct {
		what:    string,
		actor:   int,
		action:  common.AdminAction,
		target:  int,
		flag:    bool, // Ban or unban, grant or revoke, restrict or not
		text:    string, // The reason, or the new nickname
		outcome: common.DatabaseAdminOutcome,
	}
	rows := [?]Row {
		// The rank, for each of the three permissions.
		{"kick below", mod, .Kick, kicker, false, "spam", .Applied},
		{"kick without a reason", mod, .Kick, regular, false, "", .Applied},
		{"kick no role", mod, .Kick, plain, false, "", .Applied},
		{"kick an equal", mod, .Kick, otherMod, false, "spam", .Outranked},
		{"kick an equal who has a lower role too", mod, .Kick, regularMod, false, "x", .Outranked},
		{"kick above", mod, .Kick, elder, false, "spam", .Outranked},
		{"kick above, one of two roles", mod, .Kick, elderKicker, false, "spam", .Outranked},
		{"kick an admin", mod, .Kick, admin, false, "spam", .Outranked},
		{"kick an admin with a low role", mod, .Kick, lowAdmin, false, "spam", .Outranked},
		{"kick oneself", mod, .Kick, mod, false, "spam", .SelfTarget},
		{"kick nobody", mod, .Kick, unknown, false, "spam", .UnknownUser},
		{"kick with the lowest right", kicker, .Kick, keeper, false, "", .Applied},
		{"kick upward", kicker, .Kick, mod, false, "", .Outranked},
		{"the rank from one role, the right from another", elderKicker, .Kick, mod, false, "",
			.Applied},
		{"ban below", mod, .Ban, kicker, true, "spam", .Applied},
		{"ban no role", mod, .Ban, plain, true, "spam", .Applied},
		{"ban an equal", mod, .Ban, otherMod, true, "spam", .Outranked},
		{"ban above", mod, .Ban, elder, true, "spam", .Outranked},
		{"ban an admin", mod, .Ban, admin, true, "spam", .Outranked},
		{"ban oneself", mod, .Ban, mod, true, "spam", .SelfTarget},
		{"rename below", mod, .Rename, kicker, true, "hier-renamed", .Applied},
		{"rename an equal", mod, .Rename, otherMod, true, "hier-renamed", .Outranked},
		{"lock the name of an equal", mod, .Rename, otherMod, true, "", .Outranked},
		{"rename above", mod, .Rename, elder, true, "hier-renamed", .Outranked},
		{"rename an admin", mod, .Rename, admin, true, "hier-renamed", .Outranked},
		{"rename oneself", mod, .Rename, mod, true, "hier-renamed", .SelfTarget},
		{"rename to a taken name", mod, .Rename, kicker, true, "hier-plain", .NicknameTaken},
		{"rename to the same name", mod, .Rename, kicker, false, "hier-kicker", .Applied},

		// The permission. A high rank without it is worth nothing, and neither is another one.
		{"kick by rank alone", elder, .Kick, plain, false, "spam", .NotPermitted},
		{"ban by rank alone", elder, .Ban, plain, true, "spam", .NotPermitted},
		{"rename by rank alone", elder, .Rename, plain, true, "hier-renamed", .NotPermitted},
		{"kick by who manages roles", keeper, .Kick, plain, false, "spam", .NotPermitted},
		{"ban by a kicker", kicker, .Ban, plain, true, "spam", .NotPermitted},
		{"unban by a kicker", kicker, .Ban, banned, false, "", .NotPermitted},
		{"rename by a kicker", kicker, .Rename, plain, true, "hier-renamed", .NotPermitted},
		{"kick without any role", plain, .Kick, otherPlain, false, "spam", .NotPermitted},
		// The missing right is what a refusal names first: it says nothing about the target.
		{"kick nobody without the right", plain, .Kick, unknown, false, "", .NotPermitted},
		{"kick a hidden account without the right", plain, .Kick, hidden, false, "",
			.NotPermitted},

		// The reason of a ban.
		{"ban without a reason", mod, .Ban, kicker, true, "", .ReasonRequired},
		{"ban a banned account again", mod, .Ban, banned, true, "worse", .Applied},
		{"ban it again without a reason", mod, .Ban, banned, true, "", .ReasonRequired},
		{"the rank before the reason", mod, .Ban, otherMod, true, "", .Outranked},
		{"unban with a reason", mod, .Ban, banned, false, "sorry", .Applied},
		{"unban without a reason", mod, .Ban, banned, false, "", .Applied},
		{"unban an equal", mod, .Ban, bannedMod, false, "sorry", .Outranked},
		{"unban who is not banned", mod, .Ban, plain, false, "sorry", .Applied},
		{"an admin's ban needs none", admin, .Ban, plain, true, "", .Applied},

		// Accounts the requester does not see.
		{"kick a hidden account", mod, .Kick, hidden, false, "spam", .UnknownUser},
		{"ban a hidden account", mod, .Ban, hidden, true, "spam", .UnknownUser},
		{"rename a hidden account", mod, .Rename, hidden, true, "hier-renamed", .UnknownUser},
		{"kick a guest one shares a room with", mod, .Kick, guest, false, "spam", .Applied},
		{"an admin sees everyone", admin, .Kick, hidden, false, "", .Applied},

		// Admins act as before: on everyone but each other and themselves.
		{"an admin kicks the highest", admin, .Kick, elder, false, "", .Applied},
		{"an admin kicks an admin", admin, .Kick, lowAdmin, false, "", .AdminTarget},
		{"an admin bans an admin", admin, .Ban, lowAdmin, true, "x", .AdminTarget},
		{"an admin kicks themselves", admin, .Kick, admin, false, "", .SelfTarget},
		{"an admin renames an admin", admin, .Rename, lowAdmin, true, "hier-renamed", .Applied},
		{"an admin renames themselves", admin, .Rename, admin, true, "hier-renamed", .Applied},

		// What stays with admins, whatever the role.
		{"grant admin", mod, .SetRole, plain, true, "", .NotAdmin},
		{"grant admin by who manages roles", keeper, .SetRole, plain, true, "", .NotAdmin},
		{"make oneself admin", keeper, .SetRole, keeper, true, "", .NotAdmin},
		{"revoke admin", mod, .SetRole, lowAdmin, false, "", .NotAdmin},
		{"restrict", mod, .SetRestricted, plain, true, "", .NotAdmin},
		{"lift a restriction", mod, .SetRestricted, guest, false, "", .NotAdmin},
		{"an admin restricts", admin, .SetRestricted, plain, true, "", .Applied},
	}
	for &row in rows {
		run :: proc(conn: pg.Conn, data: rawptr) -> (common.DatabaseAdminOutcome, bool) {
			row := (^Row)(data)
			request := common.DatabaseAdminUserRequest {
				action       = row.action,
				actorUserId  = row.actor,
				targetUserId = row.target,
			}
			#partial switch row.action {
			case .SetRole:
				request.isAdmin = row.flag
			case .Rename:
				request.nickname = row.text
				request.locked = row.flag
			case .Kick, .StopVideo:
				request.reason = row.text
			case .Ban:
				request.banned = row.flag
				request.reason = row.text
			case .SetRestricted:
				request.restricted = row.flag
			}
			result := databaseAdminTestRun(conn, request)
			return result.outcome, result.changed
		}
		hierarchyTestRow(
			conn,
			row.what,
			row.outcome,
			run,
			&row,
			alwaysLogged = row.action == .Kick || (row.action == .Ban && row.flag),
		)
		// Protocol 58 (#230): whoever may kick someone may stop their video, and nobody else.
		if row.action == .Kick {
			row.action = .StopVideo
			what := fmt.tprintf("%s: stop video instead", row.what)
			hierarchyTestRow(conn, what, row.outcome, run, &row, alwaysLogged = true)
		}
	}

	// The last admin stays one, whoever asks.
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"DELETE FROM user_server_roles WHERE user_id = %d AND role_id = %d",
			lowAdmin,
			databaseRoleTestAdminRoleID(conn),
		),
	)
	databaseAdminTestExpect(
		conn,
		{action = .SetRole, actorUserId = admin, targetUserId = admin},
		.LastAdmin,
		"the last admin's own revoke",
	)

	// A right or a rank that changed since the client drew its menu is what counts: each action
	// here was allowed a moment ago.
	kick := common.DatabaseAdminUserRequest {
		action       = .Kick,
		actorUserId  = mod,
		targetUserId = kicker,
	}
	Change :: struct {
		what:    string,
		query:   string,
		outcome: common.DatabaseAdminOutcome,
	}
	changes := [?]Change {
		{
			"the target got a higher role",
			fmt.tprintf("INSERT INTO user_server_roles (user_id, role_id) VALUES (%d, %d)", kicker,
				elders),
			.Outranked,
		},
		{
			"the target got the requester's role",
			fmt.tprintf("INSERT INTO user_server_roles (user_id, role_id) VALUES (%d, %d)", kicker,
				mods),
			.Outranked,
		},
		{
			"the target's role was moved above",
			fmt.tprintf(
				"UPDATE server_roles SET position = position + 100 WHERE NOT builtin; " +
				"UPDATE server_roles SET position = 1 WHERE id = %d",
				kickers,
			),
			.Outranked,
		},
		{
			"the requester's role was moved below",
			fmt.tprintf("UPDATE server_roles SET position = 100 WHERE id = %d", mods),
			.Outranked,
		},
		{
			"the requester lost the role",
			fmt.tprintf("DELETE FROM user_server_roles WHERE user_id = %d", mod),
			.NotPermitted,
		},
		{
			"the role lost the permission",
			fmt.tprintf("UPDATE server_roles SET permissions = 128 WHERE id = %d", mods),
			.NotPermitted,
		},
		{
			"the role was deleted",
			fmt.tprintf("DELETE FROM server_roles WHERE id = %d", mods),
			.NotPermitted,
		},
	}
	databaseAdminTestExpect(conn, kick, .Applied, "the kick before any change")
	for change in changes {
		databaseHierarchyTestExec(conn, "SAVEPOINT hierarchy_change")
		databaseHierarchyTestExec(conn, change.query)
		databaseAdminTestExpect(conn, kick, change.outcome, change.what)
		databaseHierarchyTestExec(conn, "ROLLBACK TO SAVEPOINT hierarchy_change")
	}
}

@(test)
testRoleHierarchyOnRolesAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "hierarchy_roles")
	adminRole := databaseRoleTestAdminRoleID(conn)

	// Highest first: elders 1, keepers 2, bouncers 3, inviters 4, regulars 5, doormen 6,
	// denizens 7, spares 8.
	elders := databaseHierarchyTestRole(conn, "elders", {.CreateInvites})
	keeperPermissions := common.ServerPermissions{.ManageRoles, .KickMembers, .CreateInvites}
	keepers := databaseHierarchyTestRole(conn, "keepers", keeperPermissions)
	bouncers := databaseHierarchyTestRole(conn, "bouncers", {.KickMembers, .BanMembers})
	inviters := databaseHierarchyTestRole(conn, "inviters", {.CreateInvites})
	regulars := databaseHierarchyTestRole(conn, "regulars")
	doormen := databaseHierarchyTestRole(conn, "doormen")
	denizens := databaseHierarchyTestRole(conn, "denizens")
	spares := databaseHierarchyTestRole(conn, "spares", {.KickMembers})

	// doormen manage the hall's members; denizens open the den, a Role room.
	hall := databaseHierarchyTestID(
		conn,
		"INSERT INTO rooms (name, access) VALUES ('hall', 2) RETURNING id::text",
	)
	den := databaseHierarchyTestID(
		conn,
		"INSERT INTO rooms (name, access) VALUES ('den', 4) RETURNING id::text",
	)
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"INSERT INTO room_role_permissions (room_id, role_id, permissions) " +
			"VALUES (%d, %d, 4); " +
			"INSERT INTO room_access_roles (room_id, role_id) VALUES (%d, %d)",
			hall,
			doormen,
			den,
			denizens,
		),
	)

	admin := databaseHierarchyTestUser(conn, "role-admin", adminRole)
	elder := databaseHierarchyTestUser(conn, "role-elder", elders)
	keeper := databaseHierarchyTestUser(conn, "role-keeper", keepers)
	otherKeeper := databaseHierarchyTestUser(conn, "role-other-keeper", keepers)
	// Holds a role above the keepers and one far below them.
	elderInviter := databaseHierarchyTestUser(conn, "role-elder-inviter", elders, inviters)
	bouncer := databaseHierarchyTestUser(conn, "role-bouncer", bouncers)
	plain := databaseHierarchyTestUser(conn, "role-plain")
	guest := databaseHierarchyTestUser(conn, "role-guest")
	hidden := databaseHierarchyTestUser(conn, "role-hidden")
	// Every keeper is in the hall and the den (its members come from denizens; a keeper who is
	// in the den has that role too).
	denKeeper := databaseHierarchyTestUser(conn, "role-den-keeper", keepers, denizens)
	hallKeeper := databaseHierarchyTestUser(conn, "role-hall-keeper", keepers, doormen)
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"UPDATE users SET restricted = true WHERE id IN (%d, %d); " +
			"INSERT INTO room_members (room_id, user_id) VALUES (%d, %d), (%d, %d), (%d, %d), " +
			"(%d, %d), (%d, %d)",
			guest,
			hidden,
			hall,
			guest,
			hall,
			keeper,
			hall,
			hallKeeper,
			hall,
			denKeeper,
			den,
			denKeeper,
		),
	)
	// A role an admin and an elder hold as well as someone below the keepers.
	shared := databaseHierarchyTestRole(conn, "shared", {.CreateInvites})
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"INSERT INTO user_server_roles (user_id, role_id) VALUES (%d, %d), (%d, %d)",
			admin,
			shared,
			plain,
			shared,
		),
	)
	unknown := 99_999

	Row :: struct {
		what:        string,
		actor:       int,
		action:      common.DatabaseRoleAction,
		role:        int, // Save, Move, Delete
		below:       int, // Move
		target:      int, // SetUserRoles
		name:        string,
		permissions: common.ServerPermissions,
		roles:       []int,
		outcome:     common.DatabaseAdminOutcome,
	}
	kick := common.ServerPermissions{.KickMembers}
	rows := [?]Row {
		// Creating: with nothing one does not hold oneself.
		{what = "create", actor = keeper, action = .Save, name = "fresh", permissions = kick,
			outcome = .Applied},
		{what = "create with everything one has", actor = keeper, action = .Save, name = "fresh",
			permissions = keeperPermissions, outcome = .Applied},
		{what = "create with more", actor = keeper, action = .Save, name = "fresh",
			permissions = {.KickMembers, .BanMembers}, outcome = .NotGrantable},
		{what = "create an admin of sorts", actor = keeper, action = .Save, name = "fresh",
			permissions = common.SERVER_PERMISSIONS_ALL, outcome = .AdminOnlyPermission},
		{what = "create with a taken name", actor = keeper, action = .Save, name = "elders",
			outcome = .RoleNameTaken},
		{what = "create without the permission", actor = bouncer, action = .Save, name = "fresh",
			outcome = .NotPermitted},
		{what = "create by rank alone", actor = elder, action = .Save, name = "fresh",
			outcome = .NotPermitted},

		// Editing: only below one's rank, and only bits one holds, given or taken.
		{what = "edit below", actor = keeper, action = .Save, role = regulars,
			name = "regulars", permissions = kick, outcome = .Applied},
		{what = "rename a role below", actor = keeper, action = .Save, role = bouncers,
			name = "guards", permissions = {.KickMembers, .BanMembers}, outcome = .Applied},
		{what = "take a held permission", actor = keeper, action = .Save, role = bouncers,
			name = "bouncers", permissions = {.BanMembers}, outcome = .Applied},
		{what = "take a permission one lacks", actor = keeper, action = .Save, role = bouncers,
			name = "bouncers", permissions = kick, outcome = .NotGrantable},
		{what = "give a permission one lacks", actor = keeper, action = .Save, role = regulars,
			name = "regulars", permissions = {.BanMembers}, outcome = .NotGrantable},
		{what = "edit one's own role", actor = keeper, action = .Save, role = keepers,
			name = "keepers", permissions = keeperPermissions + {.BanMembers},
			outcome = .RoleOutranks},
		{what = "rename one's own role", actor = keeper, action = .Save, role = keepers,
			name = "lords", permissions = keeperPermissions, outcome = .RoleOutranks},
		{what = "edit above", actor = keeper, action = .Save, role = elders, name = "elders",
			outcome = .RoleOutranks},
		{what = "edit admin", actor = keeper, action = .Save, role = adminRole, name = "admin",
			permissions = common.SERVER_PERMISSIONS_ALL, outcome = .RoleOutranks},
		{what = "edit no role", actor = keeper, action = .Save, role = unknown, name = "ghost",
			outcome = .UnknownRole},
		// inviters is below, but the elder who holds it would lose nothing or gain Kick.
		{what = "widen what an elder has", actor = keeper, action = .Save, role = inviters,
			name = "inviters", permissions = {.CreateInvites, .KickMembers},
			outcome = .HolderOutranks},
		{what = "take what an elder has anyway", actor = keeper, action = .Save, role = inviters,
			name = "inviters", outcome = .Applied},
		{what = "rename a role an elder holds", actor = keeper, action = .Save, role = inviters,
			name = "greeters", permissions = {.CreateInvites}, outcome = .Applied},
		// An admin has everything whatever the role says, so nothing changes for them.
		{what = "edit a role an admin holds", actor = keeper, action = .Save, role = shared,
			name = "shared", permissions = {.CreateInvites, .KickMembers}, outcome = .Applied},
		{what = "an admin edits any role", actor = admin, action = .Save, role = elders,
			name = "elders", permissions = {.BanMembers}, outcome = .Applied},

		// Moving: the role and its new place stay below one's rank.
		{what = "move up to just below oneself", actor = keeper, action = .Move, role = regulars,
			below = keepers, outcome = .Applied},
		{what = "move down", actor = keeper, action = .Move, role = bouncers, below = spares,
			outcome = .Applied},
		{what = "move to where it is", actor = keeper, action = .Move, role = bouncers,
			below = keepers, outcome = .Applied},
		{what = "move above oneself", actor = keeper, action = .Move, role = regulars,
			below = elders, outcome = .RoleOutranks},
		{what = "move to the top", actor = keeper, action = .Move, role = regulars,
			below = adminRole, outcome = .RoleOutranks},
		{what = "move one's own role", actor = keeper, action = .Move, role = keepers,
			below = adminRole, outcome = .RoleOutranks},
		{what = "move one's own role down", actor = keeper, action = .Move, role = keepers,
			below = spares, outcome = .RoleOutranks},
		{what = "move a higher role down", actor = keeper, action = .Move, role = elders,
			below = spares, outcome = .RoleOutranks},
		{what = "move without the permission", actor = bouncer, action = .Move, role = regulars,
			below = spares, outcome = .NotPermitted},
		{what = "move admin", actor = admin, action = .Move, role = adminRole, below = spares,
			outcome = .BuiltinRole},
		{what = "move below itself", actor = admin, action = .Move, role = spares, below = spares,
			outcome = .UnknownRole},
		{what = "move below no role", actor = admin, action = .Move, role = spares,
			below = unknown, outcome = .UnknownRole},
		{what = "an admin moves to the top", actor = admin, action = .Move, role = spares,
			below = adminRole, outcome = .Applied},

		// Deleting: what the role gives must be one's own, and nobody above may hold it.
		{what = "delete below", actor = keeper, action = .Delete, role = regulars,
			outcome = .Applied},
		{what = "delete a role with more", actor = keeper, action = .Delete, role = bouncers,
			outcome = .NotGrantable},
		{what = "delete a role with more in a room", actor = keeper, action = .Delete,
			role = doormen, outcome = .NotGrantable},
		{what = "delete the key to a room one is not in", actor = keeper, action = .Delete,
			role = denizens, outcome = .NotGrantable},
		{what = "delete a role an elder holds", actor = keeper, action = .Delete, role = inviters,
			outcome = .HolderOutranks},
		{what = "delete a role an admin holds", actor = keeper, action = .Delete, role = shared,
			outcome = .HolderOutranks},
		{what = "delete one's own role", actor = keeper, action = .Delete, role = keepers,
			outcome = .RoleOutranks},
		{what = "delete a lower role one holds", actor = denKeeper, action = .Delete,
			role = denizens, outcome = .Applied},
		{what = "delete above", actor = keeper, action = .Delete, role = elders,
			outcome = .RoleOutranks},
		{what = "delete admin", actor = keeper, action = .Delete, role = adminRole,
			outcome = .RoleOutranks},
		{what = "delete without the permission", actor = elder, action = .Delete, role = regulars,
			outcome = .NotPermitted},
		{what = "an admin deletes any role", actor = admin, action = .Delete, role = elders,
			outcome = .Applied},

		// Giving: to who ranks below, a role that ranks below and gives nothing one lacks.
		{what = "give a lower role", actor = keeper, action = .SetUserRoles, target = plain,
			roles = {spares, shared}, outcome = .Applied},
		{what = "give one's own role", actor = keeper, action = .SetUserRoles, target = plain,
			roles = {keepers, shared}, outcome = .RoleOutranks},
		{what = "give a higher role", actor = keeper, action = .SetUserRoles, target = plain,
			roles = {elders}, outcome = .RoleOutranks},
		{what = "give admin", actor = keeper, action = .SetUserRoles, target = plain,
			roles = {adminRole}, outcome = .UnknownRole},
		{what = "give a role with more", actor = keeper, action = .SetUserRoles, target = plain,
			roles = {bouncers}, outcome = .NotGrantable},
		{what = "give a role with more in a room", actor = keeper, action = .SetUserRoles,
			target = plain, roles = {doormen}, outcome = .NotGrantable},
		{what = "give a role with as much in a room", actor = hallKeeper,
			action = .SetUserRoles, target = plain, roles = {doormen}, outcome = .Applied},
		{what = "give the key to a room one is not in", actor = keeper, action = .SetUserRoles,
			target = plain, roles = {denizens}, outcome = .NotGrantable},
		{what = "give the key to one's own room", actor = denKeeper, action = .SetUserRoles,
			target = plain, roles = {denizens}, outcome = .Applied},
		{what = "give it to a restricted account", actor = denKeeper, action = .SetUserRoles,
			target = guest, roles = {denizens}, outcome = .RestrictedRoom},
		{what = "give a restricted account another role", actor = denKeeper,
			action = .SetUserRoles, target = guest, roles = {spares}, outcome = .Applied},
		{what = "give a role to a hidden account", actor = keeper, action = .SetUserRoles,
			target = hidden, roles = {spares}, outcome = .UnknownUser},
		{what = "give oneself a lower role", actor = keeper, action = .SetUserRoles,
			target = keeper, roles = {keepers, spares}, outcome = .SelfTarget},
		{what = "drop one's own role", actor = keeper, action = .SetUserRoles, target = keeper,
			outcome = .SelfTarget},
		{what = "give to an equal", actor = keeper, action = .SetUserRoles, target = otherKeeper,
			roles = {keepers, spares}, outcome = .Outranked},
		{what = "take from an equal", actor = keeper, action = .SetUserRoles,
			target = otherKeeper, outcome = .Outranked},
		{what = "take a low role from someone above", actor = keeper, action = .SetUserRoles,
			target = elderInviter, roles = {elders}, outcome = .Outranked},
		{what = "take from an admin", actor = keeper, action = .SetUserRoles, target = admin,
			outcome = .Outranked},
		// The rank is enough to take a role away, whatever it gives.
		{what = "take a role with more", actor = keeper, action = .SetUserRoles, target = bouncer,
			outcome = .Applied},
		{what = "keep a role with more", actor = keeper, action = .SetUserRoles,
			target = bouncer, roles = {bouncers, spares}, outcome = .Applied},
		{what = "give without the permission", actor = bouncer, action = .SetUserRoles,
			target = plain, roles = {spares}, outcome = .NotPermitted},
		{what = "give no role there is", actor = keeper, action = .SetUserRoles, target = plain,
			roles = {unknown}, outcome = .UnknownRole},
		{what = "give nobody a role", actor = keeper, action = .SetUserRoles, target = unknown,
			roles = {spares}, outcome = .UnknownUser},
		{what = "an admin gives any role", actor = admin, action = .SetUserRoles, target = keeper,
			roles = {elders, bouncers, doormen, denizens}, outcome = .Applied},
		{what = "an admin gives a guest the key", actor = admin, action = .SetUserRoles,
			target = guest, roles = {denizens}, outcome = .Applied},
		{what = "an admin gives themselves a role", actor = admin, action = .SetUserRoles,
			target = admin, roles = {bouncers}, outcome = .Applied},
	}
	for &row in rows {
		run :: proc(conn: pg.Conn, data: rawptr) -> (common.DatabaseAdminOutcome, bool) {
			row := (^Row)(data)
			ids := make([dynamic]int, 0, len(row.roles), context.temp_allocator)
			append(&ids, ..row.roles)
			result := databaseRoleTestRun(
				conn,
				common.DatabaseRoleRequest {
					action = row.action,
					actorUserId = row.actor,
					roleId = row.role,
					name = row.name,
					permissions = row.permissions,
					belowRoleId = row.below,
					targetUserId = row.target,
					roleIds = ids,
				},
			)
			return result.outcome, result.changed
		}
		hierarchyTestRow(conn, row.what, row.outcome, run, &row)
	}

	// The order after a move, from every place to every other, one after the other: the moved
	// role directly below the named one, the others in their old order, admin on top, and the
	// answer the same as the table.
	order := databaseParseIDList(
		databaseAdminTestValue(
			conn,
			"SELECT string_agg(id::text, ',' ORDER BY position) FROM server_roles",
		),
	)
	defer delete(order)
	assert(len(order) == 10 && order[0] == adminRole, "expected ten roles, admin first")
	list :: proc(ids: []int) -> string {
		text := strings.builder_make(context.temp_allocator)
		for id, index in ids {
			fmt.sbprintf(&text, index > 0 ? ",%d" : "%d", id)
		}
		return strings.to_string(text)
	}
	for from in 1 ..< len(order) {
		for to in 0 ..< len(order) {
			if from == to {
				continue
			}
			moved, below := order[from], order[to]
			before := list(order[:])
			ordered_remove(&order, from)
			inject_at(&order, to > from ? to : to + 1, moved)

			result := databaseRoleTestMove(conn, admin, moved, below, .Applied, "a move")
			answered := make([dynamic]int, context.temp_allocator)
			for role, index in result.roles {
				append(&answered, role.id)
				assert(
					index == 0 || role.position > result.roles[index - 1].position,
					fmt.tprintf("expected rising positions, got %v", result.roles),
				)
			}
			stored := databaseAdminTestValue(
				conn,
				"SELECT string_agg(id::text, ',' ORDER BY position) FROM server_roles",
			)
			expected := list(order[:])
			assert(
				stored == expected &&
				list(answered[:]) == expected &&
				result.changed == (expected != before) &&
				result.roles[0].position == 0,
				fmt.tprintf(
					"moving %d below %d in %s: expected %s, got %s and the answer %v",
					moved,
					below,
					before,
					expected,
					stored,
					answered,
				),
			)
		}
	}

	// Positions that SQL wrote far away, up to the largest there may be, are no obstacle.
	far := [?]string {
		fmt.tprintf("UPDATE server_roles SET position = 999999999 WHERE id = %d", spares),
		fmt.tprintf(
			"UPDATE server_roles SET position = 999999999 WHERE id = %d; " +
			"UPDATE server_roles SET position = 1000000000 WHERE id = %d",
			regulars,
			spares,
		),
		"UPDATE server_roles SET position = 1000000000 - id * 3 WHERE NOT builtin",
		fmt.tprintf(
			"UPDATE server_roles SET position = 999999990 + id WHERE NOT builtin; " +
			"UPDATE server_roles SET position = 1 WHERE id = %d",
			elders,
		),
	}
	for positions in far {
		databaseHierarchyTestExec(conn, "SAVEPOINT far_positions")
		databaseHierarchyTestExec(conn, positions)
		for role in ([?]int{spares, elders, regulars}) {
			for below in ([?]int{adminRole, keepers, spares}) {
				if role == below {
					continue
				}
				result := databaseRoleTestMove(conn, admin, role, below, .Applied, positions)
				place := -1
				for listed, listIndex in result.roles {
					if listed.id == below {
						place = listIndex + 1
					}
				}
				assert(
					place > 0 && place < len(result.roles) && result.roles[place].id == role,
					fmt.tprintf("%s: expected %d below %d: %v", positions, role, below, result),
				)
			}
		}
		databaseHierarchyTestExec(conn, "ROLLBACK TO SAVEPOINT far_positions")
	}
	// A new role goes below the lowest one, so there is no place below the largest position. It
	// is refused with a sentence until a move has numbered the roles again.
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"SAVEPOINT far_positions; UPDATE server_roles SET position = 1000000000 " +
			"WHERE id = %d; SAVEPOINT far_create",
			spares,
		),
	)
	create := common.DatabaseRoleRequest {
		action      = .Save,
		actorUserId = admin,
		name        = "lowest",
	}
	response := databaseExecuteRequest(conn, create)
	assert(
		!response.success &&
		strings.contains(response.message, "There is no place below the lowest role"),
		fmt.tprintf("expected the sentence, got %v", response),
	)
	IPC__database_query_response_deinit(response)
	databaseHierarchyTestExec(conn, "ROLLBACK TO SAVEPOINT far_create")
	databaseRoleTestMove(conn, admin, spares, adminRole, .Applied, "the move that renumbers")
	databaseRoleTestExpect(conn, create, .Applied, "the role after the move")
	databaseHierarchyTestExec(conn, "ROLLBACK TO SAVEPOINT far_positions")

	// The database keeps two roles from sharing a rank, and the top for admin, for SQL too.
	probes := [?]string {
		fmt.tprintf(
			"UPDATE server_roles SET position = (SELECT position FROM server_roles " +
			"WHERE id = %d) WHERE id = %d",
			elders,
			keepers,
		),
		fmt.tprintf("UPDATE server_roles SET position = 0 WHERE id = %d", keepers),
		"UPDATE server_roles SET position = 77 WHERE builtin",
		fmt.tprintf("UPDATE server_roles SET position = 2000000000 WHERE id = %d", keepers),
	}
	for probe in probes {
		refused := databaseAdminTestValue(
			conn,
			fmt.tprintf(
				"DO $$ BEGIN %s; RAISE EXCEPTION 'accepted'; EXCEPTION WHEN check_violation " +
				"OR unique_violation THEN NULL; END $$; SELECT 'refused'",
				probe,
			),
		)
		assert(refused == "refused", fmt.tprintf("expected the table to refuse %q", probe))
	}
}
