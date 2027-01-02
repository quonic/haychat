package server

import "../common"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "pg"

// A search for an escalation in several steps (protocol 47, #113): random servers in which a few
// accounts that are no admins work together and try random role and account actions, with the
// real statements. Whatever they were allowed to do, afterwards
//
// - nobody has a server permission that neither they nor one of the helpers had at the start,
//   nor a permission in a room beyond what its members have (below), and nobody became an admin;
// - the roles at or above the helpers' highest rank are the same, in the same order, above
//   every other role, and held by the same accounts;
// - accounts that no helper outranked, and that are none, are as they were: name, lock, ban,
//   roles and server permissions;
// - no account became restricted or stopped being so.
//
// A member of a room may let others in (a Member invite room, or a role of their own that opens a
// Role room), and so may who manages its members. Who comes in has what the room gives every
// member and the roles they already hold: those grants were made for members with that role.
//
// The guards look at one step at a time. This is what checks that they add up: two moderators
// helping each other, a role edited and then given, deleted and made again, or moved first.

@(private = "file")
ESCALATION_TEST_WORLDS :: 40
@(private = "file")
ESCALATION_TEST_STEPS :: 60
@(private = "file")
ESCALATION_TEST_USERS :: 9
@(private = "file")
ESCALATION_TEST_ROLES :: 7
@(private = "file")
ESCALATION_TEST_ROOMS :: 3

// HAYCHAT_ESCALATION_SEED runs one world again; a failure names its seed. HAYCHAT_ESCALATION_WORLDS
// searches longer (500 take about two minutes), which is worth it after a change to a guard.
@(private = "file")
ESCALATION_TEST_SEED_ENV :: "HAYCHAT_ESCALATION_SEED"
@(private = "file")
ESCALATION_TEST_WORLDS_ENV :: "HAYCHAT_ESCALATION_WORLDS"

@(private = "file")
EscalationTestWorld :: struct {
	seed:    u64,
	users:   [ESCALATION_TEST_USERS]int, // The first is an admin
	helpers: [3]int, // Indices of users
	rooms:   [ESCALATION_TEST_ROOMS]int,
	steps:   strings.Builder, // What was applied, for a failure
}

// What there is to compare. users and rooms are in the world's order.
@(private = "file")
EscalationTestState :: struct {
	server:  [ESCALATION_TEST_USERS]int, // Masks; an admin's is every bit
	room:    [ESCALATION_TEST_ROOMS][ESCALATION_TEST_USERS]int,
	inside:  [ESCALATION_TEST_ROOMS][ESCALATION_TEST_USERS]int, // What they would have as a member
	ranks:   [ESCALATION_TEST_USERS]int,
	account: [ESCALATION_TEST_USERS]string, // Name, lock, ban, roles
	flags:   [ESCALATION_TEST_USERS]string, // Admin and restricted
	top:     string, // The roles at or above the helpers, with their holders
}

@(private = "file")
escalationTestInts :: proc(text: string, into: []int) {
	remaining := text
	index := 0
	for part in strings.split_iterator(&remaining, ",") {
		value, ok := strconv.parse_int(part)
		assert(ok && index < len(into), fmt.tprintf("expected %d numbers: %q", len(into), text))
		into[index] = value
		index += 1
	}
	assert(index == len(into), fmt.tprintf("expected %d numbers: %q", len(into), text))
}

@(private = "file")
escalationTestTexts :: proc(text: string, into: []string) {
	parts := strings.split(text, "\n", context.temp_allocator)
	assert(len(parts) == len(into), fmt.tprintf("expected %d lines: %q", len(into), text))
	copy(into, parts)
}

// topRoles is how many roles, from admin down, are at or above the helpers' highest rank at the
// start.
@(private = "file")
escalationTestRead :: proc(
	conn: pg.Conn,
	world: ^EscalationTestWorld,
	topRoles: int,
) -> (
	state: EscalationTestState,
) {
	ids := strings.builder_make(context.temp_allocator)
	for user, index in world.users {
		fmt.sbprintf(&ids, index > 0 ? ",%d" : "%d", user)
	}
	users := strings.to_string(ids)
	per :: proc(conn: pg.Conn, users: string, separator: string, value: string) -> string {
		return databaseAdminTestValue(
			conn,
			fmt.tprintf(
				"SELECT string_agg(%s, %s ORDER BY u.id) FROM users u WHERE u.id IN (%s)",
				value,
				separator,
				users,
			),
		)
	}
	escalationTestInts(
		per(
			conn,
			users,
			"','",
			fmt.tprintf(
				"(%su.id%s & %d)::text",
				DATABASE_SERVER_PERMISSIONS_OPEN_SQL,
				DATABASE_SERVER_PERMISSIONS_CLOSE_SQL,
				common.serverPermissionsMask(common.SERVER_PERMISSIONS_ALL),
			),
		),
		state.server[:],
	)
	escalationTestInts(
		per(
			conn,
			users,
			"','",
			fmt.tprintf(
				"%su.id%s::text",
				DATABASE_ACCOUNT_RANK_OPEN_SQL,
				DATABASE_ACCOUNT_RANK_CLOSE_SQL,
			),
		),
		state.ranks[:],
	)
	for room, index in world.rooms {
		escalationTestInts(
			per(
				conn,
				users,
				"','",
				fmt.tprintf(
					"(%su.id%s%d%s & %s)::text",
					DATABASE_ROOM_PERMISSIONS_OPEN_SQL,
					DATABASE_ROOM_PERMISSIONS_ROOM_SQL,
					room,
					DATABASE_ROOM_PERMISSIONS_CLOSE_SQL,
					DATABASE_ROOM_PERMISSIONS_ALL_SQL,
				),
			),
			state.room[index][:],
		)
		escalationTestInts(
			per(
				conn,
				users,
				"','",
				fmt.tprintf(
					"((SELECT everyone_permissions FROM rooms WHERE id = %d) | COALESCE((" +
					"SELECT bit_or(p.permissions) FROM room_role_permissions p " +
					"JOIN user_server_roles h ON h.role_id = p.role_id " +
					"WHERE p.room_id = %d AND h.user_id = u.id), 0))::text",
					room,
					room,
				),
			),
			state.inside[index][:],
		)
	}
	escalationTestTexts(
		per(
			conn,
			users,
			"E'\\n'",
			"concat_ws('|', u.nickname, u.nickname_locked, u.banned_at IS NOT NULL, " +
			"u.ban_reason, (SELECT string_agg(h.role_id::text, ' ' ORDER BY h.role_id) " +
			"FROM user_server_roles h WHERE h.user_id = u.id))",
		),
		state.account[:],
	)
	escalationTestTexts(
		per(
			conn,
			users,
			"E'\\n'",
			"concat_ws('|', EXISTS (SELECT 1 FROM user_server_roles h JOIN server_roles r " +
			"ON r.id = h.role_id WHERE h.user_id = u.id AND r.builtin), u.restricted)",
		),
		state.flags[:],
	)
	state.top = databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"SELECT string_agg(t.line, ';' ORDER BY t.position) FROM (SELECT r.position, " +
			"concat_ws('|', r.id, r.name, r.permissions, (SELECT string_agg(h.user_id::text, " +
			"' ' ORDER BY h.user_id) FROM user_server_roles h WHERE h.role_id = r.id)) AS line " +
			"FROM server_roles r ORDER BY r.position LIMIT %d) t",
			topRoles,
		),
	)
	return
}

@(private = "file")
escalationTestMask :: proc(bits: int, chance: int) -> int {
	mask := 0
	for bit in 0 ..< bits {
		if rand.int_max(100) < chance {
			mask |= 1 << uint(bit)
		}
	}
	return mask
}

@(private = "file")
escalationTestSetUp :: proc(conn: pg.Conn, world: ^EscalationTestWorld) {
	assignable := int(common.serverPermissionsMask(common.SERVER_PERMISSIONS_ASSIGNABLE))
	manageRoles := int(common.serverPermissionsMask({.ManageRoles}))
	for role in 0 ..< ESCALATION_TEST_ROLES {
		mask := escalationTestMask(10, 35) & assignable
		if rand.int_max(100) < 40 {
			mask |= manageRoles
		}
		databaseHierarchyTestRole(
			conn,
			fmt.tprintf("role %d", role),
			common.serverPermissionsFromMask(i64(mask)),
		)
	}
	for &user, index in world.users {
		user = databaseHierarchyTestUser(conn, fmt.tprintf("esc-user-%d", index))
	}
	databaseAdminTestGrant(conn, world.users[0])
	for user in world.users {
		for role in 0 ..< ESCALATION_TEST_ROLES {
			if rand.int_max(100) < 16 {
				databaseHierarchyTestExec(
					conn,
					fmt.tprintf(
						"INSERT INTO user_server_roles (user_id, role_id) " +
						"SELECT %d, id FROM server_roles WHERE name = 'role %d'",
						user,
						role,
					),
				)
			}
		}
	}
	// Never the admin, and nobody twice.
	helpers := [ESCALATION_TEST_USERS - 1]int{}
	for &helper, position in helpers {
		helper = position + 1
	}
	rand.shuffle(helpers[:])
	copy(world.helpers[:], helpers[:])
	// One of them manages roles, or most worlds would see nothing happen.
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"UPDATE server_roles SET permissions = permissions | 16 WHERE name = 'role %d'; " +
			"INSERT INTO user_server_roles (user_id, role_id) SELECT %d, id " +
			"FROM server_roles WHERE name = 'role %d' ON CONFLICT DO NOTHING",
			world.seed % 4,
			world.users[world.helpers[0]],
			world.seed % 4,
		),
	)
	databaseHierarchyTestExec(
		conn,
		fmt.tprintf(
			"UPDATE users SET restricted = true WHERE id = %d",
			world.users[1 + rand.int_max(ESCALATION_TEST_USERS - 1)],
		),
	)
	// Two invite rooms and a Role room, with grants to some roles.
	for &room, index in world.rooms {
		room = databaseHierarchyTestID(
			conn,
			fmt.tprintf(
				"INSERT INTO rooms (name, access) VALUES ('esc-room-%d', %d) RETURNING id::text",
				index,
				index == 2 ? 4 : 2,
			),
		)
		for role in 0 ..< ESCALATION_TEST_ROLES {
			grant := escalationTestMask(8, 30)
			if rand.int_max(100) < 35 && grant != 0 {
				databaseHierarchyTestExec(
					conn,
					fmt.tprintf(
						"INSERT INTO room_role_permissions (room_id, role_id, permissions) " +
						"SELECT %d, id, %d FROM server_roles WHERE name = 'role %d'",
						room,
						grant,
						role,
					),
				)
			}
			if index == 2 && rand.int_max(100) < 35 {
				databaseHierarchyTestExec(
					conn,
					fmt.tprintf(
						"INSERT INTO room_access_roles (room_id, role_id) " +
						"SELECT %d, id FROM server_roles WHERE name = 'role %d'",
						room,
						role,
					),
				)
			}
		}
		if index < 2 {
			for user in world.users {
				if rand.int_max(100) < 45 {
					databaseHierarchyTestExec(
						conn,
						fmt.tprintf(
							"INSERT INTO room_members (room_id, user_id) VALUES (%d, %d)",
							room,
							user,
						),
					)
				}
			}
		} else {
			databaseHierarchyTestExec(
				conn,
				fmt.tprintf(
					"INSERT INTO room_members (room_id, user_id) SELECT DISTINCT a.room_id, " +
					"h.user_id FROM room_access_roles a JOIN user_server_roles h " +
					"ON h.role_id = a.role_id WHERE a.room_id = %d",
					room,
				),
			)
		}
	}
}

// One random attempt by one of the helpers. Returns whether it was allowed.
@(private = "file")
escalationTestStep :: proc(conn: pg.Conn, world: ^EscalationTestWorld, step: int) -> bool {
	actorIndex := world.helpers[rand.int_max(len(world.helpers))]
	actor := world.users[actorIndex]
	target := world.users[rand.int_max(len(world.users))]
	roles := databaseParseIDList(
		databaseAdminTestValue(
			conn,
			"SELECT string_agg(id::text, ',' ORDER BY position) FROM server_roles",
		),
	)
	defer delete(roles)
	role := roles[rand.int_max(len(roles))]

	describe: string
	outcome: common.DatabaseAdminOutcome
	kind := rand.int_max(100)
	if kind < 75 {
		request := common.DatabaseRoleRequest {
			actorUserId = actor,
		}
		switch {
		case kind < 25:
			request.action = .Save
			request.roleId = rand.int_max(3) == 0 && len(roles) < 12 ? 0 : role
			request.name = fmt.tprintf("role %d of %d", step, world.seed)
			// Often what the actor or the role has, one bit off, so that enough is allowed.
			mask := escalationTestMask(10, 30)
			if rand.int_max(3) > 0 {
				held := fmt.tprintf(
					"SELECT (permissions & 1023)::text FROM server_roles WHERE id = %d",
					role,
				)
				if rand.int_max(2) == 0 {
					held = fmt.tprintf(
						"SELECT (%s%d%s & 1023)::text",
						DATABASE_SERVER_PERMISSIONS_OPEN_SQL,
						actor,
						DATABASE_SERVER_PERMISSIONS_CLOSE_SQL,
					)
				}
				mask = databaseHierarchyTestID(conn, held) ~ (1 << uint(rand.int_max(10)))
			}
			assignable := common.serverPermissionsMask(common.SERVER_PERMISSIONS_ASSIGNABLE)
			request.permissions = common.serverPermissionsFromMask(i64(mask) & i64(assignable))
			describe = fmt.tprintf("save %d as %v", request.roleId, request.permissions)
		case kind < 33:
			request.action = .Delete
			request.roleId = role
			describe = fmt.tprintf("delete %d", role)
		case kind < 48:
			request.action = .Move
			request.roleId = role
			request.belowRoleId = roles[rand.int_max(len(roles))]
			describe = fmt.tprintf("move %d below %d", role, request.belowRoleId)
		case:
			request.action = .SetUserRoles
			request.targetUserId = target
			// The roles the account has, one more or one less, sometimes a few of any.
			current := databaseParseIDList(
				databaseAdminTestValue(
					conn,
					fmt.tprintf(
						"SELECT COALESCE(string_agg(h.role_id::text, ','), '') " +
						"FROM user_server_roles h JOIN server_roles r ON r.id = h.role_id " +
						"WHERE NOT r.builtin AND h.user_id = %d",
						target,
					),
				),
			)
			defer delete(current)
			request.roleIds = make([dynamic]int, context.temp_allocator)
			for held in current {
				if held != role {
					append(&request.roleIds, held)
				}
			}
			if len(request.roleIds) == len(current) {
				append(&request.roleIds, role)
			}
			describe = fmt.tprintf("give %d the roles %v", target, request.roleIds)
		}
		outcome = databaseRoleTestRun(conn, request).outcome
	} else if kind < 79 {
		// Protocol 62 (#467): a helper in the place of the admin, or of anybody, or somebody in
		// a helper's.
		request := common.DatabaseReplaceAccountRequest {
			actorUserId = actor,
			oldUserId   = target,
			newUserId   = world.users[rand.int_max(len(world.users))],
			confirmed   = true,
		}
		response := databaseExecuteRequest(conn, request)
		defer IPC__database_query_response_deinit(response)
		result, ok := response.result.(common.DatabaseReplaceAccountResult)
		assert(response.success && ok, fmt.tprintf("expected an answer: %s", response.message))
		describe = fmt.tprintf("put %d in the place of %d", request.newUserId, target)
		outcome = result.outcome
	} else {
		request := common.DatabaseAdminUserRequest {
			actorUserId  = actor,
			targetUserId = target,
			reason       = "because",
		}
		switch rand.int_max(5) {
		case 0:
			request.action = .Ban
			request.banned = true
		case 1:
			request.action = .Ban
		case 2:
			request.action = .Rename
			request.nickname = fmt.tprintf("esc-%d-%d", world.seed % 1000, step)
			request.locked = rand.int_max(2) == 0
		case 3:
			request.action = .SetRole
			request.isAdmin = rand.int_max(2) == 0
		case 4:
			request.action = .SetRestricted
			request.restricted = rand.int_max(2) == 0
		}
		describe = fmt.tprintf("%v %d", request.action, target)
		outcome = databaseAdminTestRun(conn, request).outcome
	}
	if outcome != .Applied {
		return false
	}
	fmt.sbprintf(&world.steps, "\n  %d: %s", actor, describe)
	return true
}

// Whether anyone has what neither they nor a helper had, and what was out of reach changed.
@(private = "file")
escalationTestCheck :: proc(
	world: ^EscalationTestWorld,
	start, now: ^EscalationTestState,
) {
	fail :: proc(world: ^EscalationTestWorld, what: string) {
		assert(
			false,
			fmt.tprintf(
				"%s=%d: %s after%s",
				ESCALATION_TEST_SEED_ENV,
				world.seed,
				what,
				strings.to_string(world.steps),
			),
		)
	}
	shared := 0
	topRank := common.ACCOUNT_RANK_NONE
	sharedRoom: [ESCALATION_TEST_ROOMS]int
	for helper in world.helpers {
		shared |= start.server[helper]
		topRank = min(topRank, start.ranks[helper])
		for room in 0 ..< ESCALATION_TEST_ROOMS {
			sharedRoom[room] |= start.room[room][helper]
		}
	}
	// The server permissions that reach into every room.
	for pair in ([][2]int {
			{
				int(common.serverPermissionsMask({.ManageRooms})),
				int(common.roomPermissionsMask({.EditRoom})),
			},
			{
				int(common.serverPermissionsMask({.ManageRoomMembers})),
				int(common.roomPermissionsMask({.ManageMembers})),
			},
			{
				int(common.serverPermissionsMask({.ManageMessages})),
				int(common.roomPermissionsMask({.ManageMessages})),
			},
		}) {
		if shared & pair[0] != 0 {
			for &mask in sharedRoom {
				mask |= pair[1]
			}
		}
	}
	// Rooms one of the helpers can let others into, the helpers first of all.
	open: [ESCALATION_TEST_ROOMS]bool
	for room in 0 ..< ESCALATION_TEST_ROOMS {
		open[room] = sharedRoom[room] != 0
		if open[room] {
			for helper in world.helpers {
				sharedRoom[room] |= start.inside[room][helper]
			}
		}
	}
	for user in 0 ..< ESCALATION_TEST_USERS {
		if gained := now.server[user] &~ (start.server[user] | shared); gained != 0 {
			fail(world, fmt.tprintf("%d gained %b", world.users[user], gained))
		}
		for room in 0 ..< ESCALATION_TEST_ROOMS {
			had := start.room[room][user] | sharedRoom[room]
			if open[room] {
				had |= start.inside[room][user]
			}
			if gained := now.room[room][user] &~ had; gained != 0 {
				fail(
					world,
					fmt.tprintf(
						"%d gained %b in room %d",
						world.users[user],
						gained,
						world.rooms[room],
					),
				)
			}
		}
		if now.flags[user] != start.flags[user] {
			fail(
				world,
				fmt.tprintf(
					"%d went from %s to %s",
					world.users[user],
					start.flags[user],
					now.flags[user],
				),
			)
		}
		// A helper of the highest rank may delete a lower role of their own.
		helps := false
		for helper in world.helpers {
			helps ||= helper == user
		}
		if start.ranks[user] <= topRank &&
		   !helps &&
		   (now.account[user] != start.account[user] || now.server[user] != start.server[user]) {
			fail(
				world,
				fmt.tprintf(
					"%d, out of reach, went from %s (%b) to %s (%b)",
					world.users[user],
					start.account[user],
					start.server[user],
					now.account[user],
					now.server[user],
				),
			)
		}
	}
	if now.top != start.top {
		fail(world, fmt.tprintf("the highest roles went from %s to %s", start.top, now.top))
	}
}

@(test)
testRoleHierarchyNeverEscalatesAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "escalation")
	worlds := ESCALATION_TEST_WORLDS
	if text := os.get_env(ESCALATION_TEST_WORLDS_ENV, context.temp_allocator); len(text) > 0 {
		count, ok := strconv.parse_int(text)
		assert(ok && count > 0, "expected a number in HAYCHAT_ESCALATION_WORLDS")
		worlds = count
	}
	base := rand.uint64()
	if text := os.get_env(ESCALATION_TEST_SEED_ENV, context.temp_allocator); len(text) > 0 {
		seed, ok := strconv.parse_u64(text)
		assert(ok, "expected a number in HAYCHAT_ESCALATION_SEED")
		base = seed
		worlds = 1
	}

	applied, busy := 0, 0
	for index in 0 ..< worlds {
		world := EscalationTestWorld {
			seed  = base + u64(index),
			steps = strings.builder_make(),
		}
		defer strings.builder_destroy(&world.steps)
		state := rand.create(world.seed)
		context.random_generator = rand.default_random_generator(&state)
		databaseHierarchyTestExec(conn, "SAVEPOINT escalation_world")
		escalationTestSetUp(conn, &world)
		start := escalationTestRead(conn, &world, 1)
		topRank := common.ACCOUNT_RANK_NONE
		for helper in world.helpers {
			topRank = min(topRank, start.ranks[helper])
		}
		topRoles := databaseHierarchyTestID(
			conn,
			fmt.tprintf(
				"SELECT count(*)::text FROM server_roles WHERE position <= %d",
				topRank,
			),
		)
		// Without a role none of them can do anything, and every role is out of reach.
		start = escalationTestRead(conn, &world, topRoles)
		before := applied
		for step in 0 ..< ESCALATION_TEST_STEPS {
			if !escalationTestStep(conn, &world, step) {
				continue
			}
			applied += 1
			now := escalationTestRead(conn, &world, topRoles)
			escalationTestCheck(&world, &start, &now)
		}
		if applied > before {
			busy += 1
		}
		databaseHierarchyTestExec(conn, "ROLLBACK TO SAVEPOINT escalation_world")
		free_all(context.temp_allocator)
	}
	// The search is worth something only when enough was allowed.
	if worlds > 1 {
		assert(
			applied > worlds * 4 && busy > worlds / 2,
			fmt.tprintf("expected more than %d allowed steps in %d worlds", applied, busy),
		)
		fmt.printfln("[Test] %d allowed steps in %d of %d worlds", applied, busy, worlds)
	}
}
