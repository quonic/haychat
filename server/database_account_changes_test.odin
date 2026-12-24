package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "pg"

// Roles, bans and names changed with SQL (#75), against a real PostgreSQL when
// HAYCHAT_DATABASE_SQL_TEST=1 (dev/live-proof.sh --all and --sql): migration 23's triggers, the
// statements of database_account_changes.odin, and the whole way from an operator's SQL on
// another connection through the listener thread and the router to the sessions. What the
// router makes of each answer is in router_known_accounts_test.odin; a ban's encrypted rooms
// are in database_room_log_test.odin.

// The DO block of deploy/sql/make-admin.sql, as the file has it, with the setting its psql line
// makes.
ACCOUNT_CHANGES_TEST_MAKE_ADMIN_HELPER :: #load("../deploy/sql/make-admin.sql", string)

@(private = "file")
accountChangesTestMakeAdmin :: proc(conn: pg.Conn, nickname: string) {
	helper := ACCOUNT_CHANGES_TEST_MAKE_ADMIN_HELPER
	start := strings.index(helper, "DO $$")
	end := strings.last_index(helper, "$$;")
	assert(start >= 0 && end > start, "expected one DO block in make-admin.sql")
	databaseDefaultRoomTestExec(
		conn,
		"run make-admin.sql",
		fmt.tprintf(
			"BEGIN; SELECT set_config('haychat.owner', '%s', true); %s COMMIT",
			nickname,
			helper[start:end + 3],
		),
	)
}

// Migration 23 from version 22 with rows: nothing changes, each trigger notifies its channel
// with the right ID exactly when something clients are told about changed, and the tables of
// removed edits are empty and follow their message.
@(test)
testDatabaseChangesMigrationUpgradesVersion22AgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, schema := databaseMigrationTestOpen(t, "database_changes_v22")
	_ = schema

	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:22])
	databaseDefaultRoomTestExec(
		conn,
		"fill version 22 schema",
		DATABASE_MIGRATION_TEST_SIGNED_ROWS_SQL +
		"; INSERT INTO chat_message_edits (message_id, sender_user_id, client_message_id, " +
		"content, signature) VALUES (1, 1, decode(repeat('11', 16), 'hex'), 'edited', " +
		"decode(repeat('ab', 64), 'hex')); " +
		"UPDATE chat_messages SET edit_count = 1, edited_at = now() WHERE id = 1",
	)
	kept := databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_KEPT_FINGERPRINT_SQL)
	EDITS_SQL :: "SELECT string_agg(id || ':' || content, ',' ORDER BY id) FROM chat_message_edits"
	edits := databaseMigrationTestValue(conn, EDITS_SQL)

	outcome := databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:23])
	assert(
		outcome == DatabaseMigrationOutcome{previousVersion = 22, version = 23},
		fmt.tprintf("expected only migration 23 to run, got %v", outcome),
	)
	databaseMigrationTestValidationPassesFor(conn, DATABASE_MIGRATIONS[:23])
	assert(
		databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_KEPT_FINGERPRINT_SQL) == kept &&
		databaseMigrationTestValue(conn, EDITS_SQL) == edits,
		"expected every account, role, room, membership and edit intact",
	)

	// This connection hears its own notifications once each statement commits. Channels are
	// database-wide, so other tests' schemas may add IDs: each step looks only for its own, far
	// above theirs.
	databaseDefaultRoomTestExec(
		conn,
		"listen",
		"INSERT INTO users (id, nickname) VALUES (910000001, 'far-dora'); " +
		"LISTEN haychat_roles; LISTEN haychat_accounts",
	)
	ACCOUNT :: 910000001
	ROLE :: 920000001
	steps := [?]struct {
		sql:     string,
		account: bool,
		role:    bool,
	} {
		{"UPDATE users SET nickname = 'far-dora2' WHERE id = 910000001", true, false},
		{"UPDATE users SET nickname_locked = true WHERE id = 910000001", true, false},
		{
			"UPDATE users SET banned_at = now(), ban_reason = 'spam' WHERE id = 910000001",
			true,
			false,
		},
		// Still banned, for another reason or since another time: nothing clients show.
		{
			"UPDATE users SET banned_at = now() + interval '1 s', ban_reason = 'x' " +
			"WHERE id = 910000001",
			false,
			false,
		},
		{"UPDATE users SET banned_at = NULL, ban_reason = '' WHERE id = 910000001", true, false},
		// Written again as they are, and columns with other channels or none.
		{
			"UPDATE users SET nickname = nickname, nickname_locked = nickname_locked, " +
			"restricted = true WHERE id = 910000001",
			false,
			false,
		},
		{
			"INSERT INTO server_roles (id, name, permissions) VALUES (920000001, 'far', 1)",
			false,
			true,
		},
		{"UPDATE server_roles SET permissions = 3 WHERE id = 920000001", false, true},
		{
			"INSERT INTO user_server_roles (user_id, role_id) VALUES (910000001, 920000001)",
			true,
			false,
		},
		// The cascade takes the role off the account.
		{"DELETE FROM server_roles WHERE id = 920000001", true, true},
		{
			"BEGIN; UPDATE users SET nickname = 'far-dora3' WHERE id = 910000001; ROLLBACK",
			false,
			false,
		},
	}
	for step in steps {
		databaseDefaultRoomTestExec(conn, "change something", step.sql)
		batch: DatabaseChangeBatch
		defer DatabaseChangeBatch_deinit(&batch)
		assert(databaseListenerPoll(conn, &batch, 0), "expected the connection to stay up")
		account, role := false, false
		for id in batch.ids[.Accounts] {
			account ||= id == ACCOUNT
		}
		for id in batch.ids[.Roles] {
			role ||= id == ROLE
		}
		assert(
			account == step.account && role == step.role,
			fmt.tprintf(
				"expected %q to notify account %v, role %v, got %v and %v",
				step.sql,
				step.account,
				step.role,
				account,
				role,
			),
		)
	}
	databaseDefaultRoomTestExec(conn, "unlisten", "UNLISTEN *")

	// Removed edits: one ID and one chain position per sender, gone with their message.
	databaseDefaultRoomTestExec(
		conn,
		"reserve",
		"INSERT INTO chat_message_removed_edits VALUES " +
		"(1, 1, decode(repeat('21', 16), 'hex'), decode(repeat('31', 16), 'hex'), 4); " +
		"INSERT INTO direct_message_removed_edits VALUES " +
		"(1, 1, decode(repeat('22', 16), 'hex'))",
	)
	refusals := [?]struct {
		sql:       string,
		violation: string,
	} {
		{
			"INSERT INTO chat_message_removed_edits VALUES " +
			"(1, 1, decode(repeat('21', 16), 'hex'), NULL, NULL)",
			"unique_violation",
		},
		{
			"INSERT INTO chat_message_removed_edits VALUES " +
			"(1, 1, decode(repeat('23', 16), 'hex'), decode(repeat('31', 16), 'hex'), 4)",
			"unique_violation",
		},
		{
			"INSERT INTO chat_message_removed_edits VALUES " +
			"(1, 1, decode(repeat('24', 16), 'hex'), decode(repeat('31', 16), 'hex'), NULL)",
			"check_violation",
		},
		{
			"INSERT INTO direct_message_removed_edits VALUES " +
			"(1, 1, decode(repeat('22', 16), 'hex'))",
			"unique_violation",
		},
		{
			"INSERT INTO direct_message_removed_edits VALUES (1, 1, decode('22', 'hex'))",
			"check_violation",
		},
	}
	for refusal in refusals {
		refused := databaseMigrationTestValue(
			conn,
			fmt.tprintf(
				"DO $$ BEGIN %s; RAISE EXCEPTION 'accepted'; EXCEPTION WHEN %s " +
				"THEN NULL; END $$; SELECT 'refused'",
				refusal.sql,
				refusal.violation,
			),
		)
		assert(
			refused == "refused",
			fmt.tprintf("expected a %s for %q", refusal.violation, refusal.sql),
		)
	}
	databaseDefaultRoomTestExec(
		conn,
		"delete the messages",
		"DELETE FROM chat_messages WHERE id = 1; DELETE FROM direct_messages WHERE id = 1",
	)
	left := databaseMigrationTestValue(
		conn,
		"SELECT (SELECT count(*) FROM chat_message_removed_edits) || '/' || " +
		"(SELECT count(*) FROM direct_message_removed_edits)",
	)
	assert(left == "0/0", fmt.tprintf("expected the reservations to cascade, got %s", left))
}

@(test)
testDatabaseChangesMigrationKeepsItsShape :: proc(t: ^testing.T) {
	_ = t
	migration := DATABASE_MIGRATIONS[22]
	assert(
		migration.version == 23 && migration.name == "database changes",
		fmt.tprintf("expected migration 23 to be the database changes, got %v", migration),
	)
	assert(
		!strings.contains(migration.sql, "DROP ") &&
		!strings.contains(migration.sql, "DELETE FROM") &&
		!strings.contains(migration.sql, "ALTER TABLE"),
		"expected migration 23 to drop, delete and alter nothing",
	)
	// The listener LISTENs on exactly the names the triggers notify.
	for channel in ([]DatabaseChangeChannel{.Roles, .Accounts}) {
		assert(
			strings.contains(
				migration.sql,
				fmt.tprintf("('%s'", DATABASE_CHANGE_CHANNEL_NAMES[channel]),
			),
			fmt.tprintf("expected migration 23 to notify %v's channel", channel),
		)
	}
	assert(
		strings.contains(DATABASE_SCHEMA_VALIDATION_SQL, "account and role notify triggers") &&
		strings.contains(DATABASE_SCHEMA_VALIDATION_SQL, "chat_message_removed_edits columns"),
		"expected schema validation to require migration 23's checks",
	)
}

// The statements alone: what is read, the Role rooms brought in line with the roles, and that
// asking again changes nothing.
@(test)
testAccountChangeStatementsAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "account_changes")
	admin := databaseAdminTestUser(conn, "ac-admin")
	databaseAdminTestGrant(conn, admin)
	bob := databaseAdminTestUser(conn, "ac-bob")
	carol := databaseAdminTestUser(conn, "ac-carol")
	databaseDefaultRoomTestExec(
		conn,
		"roles and a Role room",
		fmt.tprintf(
			"INSERT INTO server_roles (id, name, permissions) VALUES (71, 'crew', 1), " +
			"(72, 'deck', 0); " +
			"INSERT INTO rooms (id, name, access) VALUES (81, 'bridge', 4), (82, 'lounge', 1); " +
			"INSERT INTO room_access_roles (room_id, role_id) VALUES (81, 71); " +
			"INSERT INTO room_members (room_id, user_id) VALUES (81, %d), (82, %d), (82, %d); " +
			"INSERT INTO user_server_roles (user_id, role_id) VALUES (%d, 71); " +
			"INSERT INTO room_read_markers (room_id, user_id, last_read_message_id) " +
			"VALUES (81, %d, 0), (82, %d, 0)",
			carol,
			bob,
			carol,
			bob,
			carol,
			carol,
		),
	)

	known := databaseExecuteRequest(conn, common.DatabaseKnownAccountsRequest{})
	defer IPC__database_query_response_deinit(known)
	loaded, loadedOK := known.result.(common.DatabaseKnownAccountsResult)
	assert(
		known.success && loadedOK && len(loaded.accounts) == 3 && len(loaded.roles) == 3,
		fmt.tprintf("expected three accounts and three roles, got %v", known),
	)
	assert(
		loaded.accounts[0].userId == admin &&
		loaded.accounts[0].permissions == common.SERVER_PERMISSIONS_ALL &&
		loaded.accounts[1].userId == bob &&
		loaded.accounts[1].nickname == "ac-bob" &&
		len(loaded.accounts[1].roleIds) == 1 &&
		loaded.accounts[1].roleIds[0] == 71 &&
		loaded.accounts[1].permissions == common.serverPermissionsFromMask(1),
		fmt.tprintf("expected the accounts as they are, got %v", loaded.accounts),
	)

	// Bob holds crew without being in its room, carol is in it without holding it: SQL that
	// moved the role. Role 71 names bob, the account ID carol, and 73 does not exist.
	run :: proc(conn: pg.Conn, userID, first, second: int) -> common.DatabaseQueryResponse {
		request := common.DatabaseAccountChangesRequest {
			userIds = make([dynamic]int),
			roleIds = make([dynamic]int),
		}
		defer IPC__database_query_request_deinit(request)
		append(&request.userIds, userID)
		append(&request.roleIds, first, second)
		return databaseExecuteRequest(conn, request)
	}
	response := run(conn, carol, 71, 73)
	defer IPC__database_query_response_deinit(response)
	changes, changesOK := response.result.(common.DatabaseAccountChangesResult)
	assert(
		response.success && changesOK,
		fmt.tprintf("expected the changes read: %s", response.message),
	)
	assert(
		len(changes.roles) == 1 &&
		changes.roles[0].name == "crew" &&
		len(changes.deletedRoleIds) == 1 &&
		changes.deletedRoleIds[0] == 73,
		fmt.tprintf("expected crew read and 73 gone, got %v", changes),
	)
	assert(
		len(changes.accounts) == 2 &&
		changes.accounts[0].account.user.id == bob &&
		changes.accounts[1].account.user.id == carol,
		fmt.tprintf("expected bob through his role and carol, got %v", changes.accounts),
	)
	joined, left := 0, 0
	for change in changes.membershipChanges {
		assert(change.roomId == 81, "expected only the Role room touched")
		if change.joined {
			joined = change.userId
		} else {
			left = change.userId
		}
	}
	assert(
		len(changes.membershipChanges) == 2 && joined == bob && left == carol,
		fmt.tprintf("expected bob in and carol out, got %v", changes.membershipChanges),
	)
	rows := databaseAdminTestValue(
		conn,
		"SELECT (SELECT string_agg(room_id || ':' || user_id, ',' ORDER BY room_id, user_id) " +
		"FROM room_members) || ' ' || (SELECT string_agg(room_id::text, ',') " +
		"FROM room_read_markers)",
	)
	assert(
		rows == fmt.tprintf("81:%d,82:%d,82:%d 82", bob, bob, carol),
		fmt.tprintf("expected the rooms in line and carol's marker gone, got %q", rows),
	)

	again := run(conn, carol, 71, 72)
	defer IPC__database_query_response_deinit(again)
	repeated, repeatedOK := again.result.(common.DatabaseAccountChangesResult)
	assert(
		again.success && repeatedOK && len(repeated.membershipChanges) == 0,
		"expected a second read to change nothing",
	)
}

// One signed-in session of the end-to-end test.
@(private = "file")
AccountChangesTestPeer :: struct {
	peerID:   u32,
	userID:   int,
	nickname: string,
	isAdmin:  bool,
}

@(private = "file")
accountChangesTestClear :: proc(messages: ^[dynamic]RouterChangeTestMessage) {
	for message in messages {
		delete(message.payload)
	}
	clear(messages)
}

// The last ServerAccountUpdated peerID got; its nickname is in the temp allocator.
@(private = "file")
accountChangesTestAccountUpdate :: proc(
	messages: []RouterChangeTestMessage,
	peerID: u32,
) -> (
	common.ServerAccountUpdatedPayload,
	bool,
) {
	#reverse for message in messages {
		if message.peerID == peerID && message.messageType == .ServerAccountUpdated {
			updated: common.ServerAccountUpdatedPayload
			assert(cbor.unmarshal(message.payload, &updated) == nil, "expected its payload")
			nickname := updated.nickname
			updated.nickname = strings.clone(nickname, context.temp_allocator)
			delete(nickname)
			return updated, true
		}
	}
	return {}, false
}

// How many ServerUserUpdated about userID peerID got, and what the last one said.
@(private = "file")
accountChangesTestUserUpdates :: proc(
	messages: []RouterChangeTestMessage,
	peerID: u32,
	userID: int,
) -> (
	count: int,
	isAdmin, isBanned: bool,
	roles: int,
) {
	for message in messages {
		if message.peerID != peerID || message.messageType != .ServerUserUpdated {
			continue
		}
		updated: common.ServerUserUpdatedPayload
		assert(cbor.unmarshal(message.payload, &updated) == nil, "expected its payload")
		if updated.user.id == userID {
			count += 1
			isAdmin, isBanned = updated.user.isAdmin, updated.user.isBanned
			roles = len(updated.user.roleIds)
		}
		common.UserSummary_deinit(&updated.user)
	}
	return
}

// What the last ServerListRooms peerID got lets it do in roomID.
@(private = "file")
accountChangesTestRoomPermissions :: proc(
	messages: []RouterChangeTestMessage,
	peerID: u32,
	roomID: int,
) -> (
	common.RoomPermissions,
	bool,
) {
	#reverse for message in messages {
		if message.peerID != peerID || message.messageType != .ServerListRooms {
			continue
		}
		listed: common.ServerListRoomsPayload
		err := cbor.unmarshal(message.payload, &listed, allocator = context.temp_allocator)
		assert(err == nil, "expected its payload")
		for room in listed.rooms {
			if room.id == roomID {
				return room.myPermissions, true
			}
		}
		return {}, false
	}
	return {}, false
}

// #75 acceptance: deploy/sql/make-admin.sql run while clients are connected, and then the other
// changes an operator can make to roles, bans and names, reach the sessions as the messages of a
// client-made change; and an admin's own action, which fires the same triggers, is told once.
@(test)
testAccountChangesInTheDatabaseReachSessionsAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)

	conn, schema := databaseMigrationTestOpen(t, "account_notify")
	_ = schema
	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:])
	adminID := databaseAdminTestUser(conn, "sql-admin")
	bobID := databaseAdminTestUser(conn, "sql-bob")
	erinID := databaseAdminTestUser(conn, "sql-erin")
	accountChangesTestMakeAdmin(conn, "sql-admin")

	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	transports: [3]common.TransportState
	defer for &transport in transports {
		common.TransportState_deinit(&transport)
	}
	peers: [3]RouterTestPeer
	signIns := [3]AccountChangesTestPeer {
		{1, adminID, "sql-admin", true},
		{2, bobID, "sql-bob", false},
		{3, erinID, "sql-erin", false},
	}
	for account, index in signIns {
		peers[index] = RouterTestPeer {
			peerID    = account.peerID,
			transport = &transports[index],
		}
		if account.peerID != 1 {
			h.state.connectedPeers[account.peerID] = true
			MainRouterState_setPeerSession(&h.state, account.peerID, RouterPeerSession_init())
		}
		transports[index] = routerCompleteHandshake(
			&h,
			account.peerID,
			userID = account.userID,
			nickname = account.nickname,
			isAdmin = account.isAdmin,
		)
		collected := routerChangeTestCollect(&h, peers[:index + 1])
		RouterChangeTestMessages_deinit(&collected)
		routerChangeTestDropQueries(&h)
	}

	holder := new(DatabaseNotifyTestListener)
	testing.cleanup(t, databaseNotifyTestCleanup, holder)
	holder.listener = databaseChangeListenerStart(
		databaseListenerConninfo(databaseSQLTestConfig()),
		h.databaseFd,
	)
	assert(holder.listener != nil, "expected the listener thread to start")
	// Before the harness's IPC state goes: the thread sends through it.
	defer databaseNotifyTestStop(holder)

	messages := make([dynamic]RouterChangeTestMessage)
	defer RouterChangeTestMessages_deinit(&messages)
	deadline := time.tick_add(time.tick_now(), 30 * time.Second)
	for !h.state.knownAccountsLoaded {
		databaseNotifyTestPump(&h, conn, peers[:], &messages, deadline, "expected a listener")
	}
	accountChangesTestClear(&messages)

	// make-admin.sql: erin's own session, and everyone's user list.
	accountChangesTestMakeAdmin(conn, "sql-erin")
	for {
		updated, found := accountChangesTestAccountUpdate(messages[:], 3)
		if found && routerChangeTestCount(messages[:], 3, .ServerListRooms) > 0 {
			assert(
				updated.isAdmin && updated.permissions == common.SERVER_PERMISSIONS_ALL,
				fmt.tprintf("expected erin told she is an admin, got %v", updated),
			)
			break
		}
		databaseNotifyTestPump(&h, conn, peers[:], &messages, deadline, "expected erin an admin")
	}
	for peer in peers {
		count, isAdmin, _, _ := accountChangesTestUserUpdates(messages[:], peer.peerID, erinID)
		assert(
			count == 1 && isAdmin,
			fmt.tprintf("expected peer %d told once, got %d", peer.peerID, count),
		)
	}
	accountChangesTestClear(&messages)

	// An admin's own grant: its statement fires the same trigger. The operator's rename after
	// it is the mark that the grant's notification was handled too.
	routerTestSendSealed(
		&h,
		peers[2].transport,
		peers[2].peerID,
		.ClientAdminSetRole,
		common.ClientAdminSetRolePayload{userId = bobID, isAdmin = true},
	)
	for routerChangeTestCount(messages[:], 3, .ServerAdminActionResult) == 0 {
		databaseNotifyTestPump(&h, conn, peers[:], &messages, deadline, "expected bob an admin")
	}
	databaseDefaultRoomTestExec(
		conn,
		"rename erin",
		fmt.tprintf(
			"UPDATE users SET nickname = 'sql-erin2', nickname_locked = true WHERE id = %d",
			erinID,
		),
	)
	for {
		updated, found := accountChangesTestAccountUpdate(messages[:], 3)
		if found && updated.nickname == "sql-erin2" {
			assert(updated.nicknameLocked && updated.isAdmin, "expected the lock and the role")
			break
		}
		databaseNotifyTestPump(&h, conn, peers[:], &messages, deadline, "expected erin renamed")
	}
	bobUpdates, bobIsAdmin, _, _ := accountChangesTestUserUpdates(messages[:], 1, bobID)
	assert(
		bobUpdates == 1 &&
		bobIsAdmin &&
		routerChangeTestCount(messages[:], 2, .ServerAccountUpdated) == 1,
		fmt.tprintf("expected the client-made grant told once, got %d", bobUpdates),
	)
	accountChangesTestClear(&messages)

	// A role made, given and deleted in the database, with its Role room and its grant in a
	// Public room where everyone else may only write. It gives no server permission, so its
	// room permissions are all its holder loses with it.
	databaseDefaultRoomTestExec(
		conn,
		"a role and its room",
		fmt.tprintf(
			"BEGIN; INSERT INTO server_roles (id, name, permissions) VALUES (71, 'crew', 0); " +
			"INSERT INTO rooms (id, name, access) VALUES (81, 'bridge', 4); " +
			"INSERT INTO room_access_roles (room_id, role_id) VALUES (81, 71); " +
			"INSERT INTO rooms (id, name, access, everyone_permissions) " +
			"VALUES (82, 'stage', 1, 1); " +
			"INSERT INTO room_members (room_id, user_id) VALUES (82, %d); " +
			"INSERT INTO room_role_permissions (room_id, role_id, permissions) " +
			"VALUES (82, 71, 2); " +
			"DELETE FROM user_server_roles WHERE user_id = %d; " +
			"INSERT INTO user_server_roles (user_id, role_id) VALUES (%d, 71); COMMIT",
			bobID,
			bobID,
			bobID,
		),
	)
	for routerChangeTestCount(messages[:], 2, .ServerRoomMembershipChanged) == 0 ||
	    routerChangeTestCount(messages[:], 2, .ServerListRooms) == 0 {
		databaseNotifyTestPump(&h, conn, peers[:], &messages, deadline, "expected bob in the crew")
	}
	roleAt, bobAt := -1, -1
	for message, index in messages {
		if message.peerID == 1 && message.messageType == .ServerRoleUpdated {
			roleAt = index
		}
		if message.peerID == 1 && message.messageType == .ServerUserUpdated {
			bobAt = index
		}
	}
	assert(
		roleAt >= 0 && bobAt > roleAt,
		fmt.tprintf("expected the role before the account that holds it, got %d, %d", roleAt,
			bobAt),
	)
	bobCrew, bobCrewFound := accountChangesTestAccountUpdate(messages[:], 2)
	assert(
		bobCrewFound && !bobCrew.isAdmin && bobCrew.permissions == {},
		fmt.tprintf("expected bob no longer an admin, got %v", bobCrew),
	)
	stage, _ := accountChangesTestRoomPermissions(messages[:], 2, 82)
	assert(
		stage == {.SendMessages, .SpeakInVoice},
		fmt.tprintf("expected the crew to speak on the stage, got %v", stage),
	)
	accountChangesTestClear(&messages)

	// The cascade notifies bob before the role, and the listener may read the two in one pass or
	// in two. Written once more first, the role comes first either way: then bob's own
	// notification finds nothing changed, and only the role's can bring his room list.
	databaseDefaultRoomTestExec(
		conn,
		"drop the role",
		"BEGIN; UPDATE server_roles SET name = 'crew' WHERE id = 71; " +
		"DELETE FROM server_roles WHERE id = 71; COMMIT",
	)
	for routerChangeTestCount(messages[:], 2, .ServerRoleDeleted) == 0 ||
	    routerChangeTestCount(messages[:], 2, .ServerRoomMembershipChanged) == 0 ||
	    routerChangeTestCount(messages[:], 2, .ServerListRooms) == 0 {
		databaseNotifyTestPump(&h, conn, peers[:], &messages, deadline, "expected crew gone")
	}
	stage, _ = accountChangesTestRoomPermissions(messages[:], 2, 82)
	assert(
		stage == {.SendMessages},
		fmt.tprintf("expected bob told he may no longer speak on the stage, got %v", stage),
	)
	members := databaseMigrationTestValue(
		conn,
		"SELECT count(*)::text FROM room_members WHERE room_id = 81",
	)
	assert(members == "0", fmt.tprintf("expected the Role room empty, got %s", members))
	accountChangesTestClear(&messages)

	// A ban ends bob's session with its reason, as an admin's does, also when the first read of
	// it fails: a statement error (here a table that is away) restarts nothing, so the router
	// has to ask again.
	databaseDefaultRoomTestExec(
		conn,
		"ban bob while the read cannot work",
		fmt.tprintf(
			"ALTER TABLE room_access_roles RENAME TO room_access_roles_away; " +
			"UPDATE users SET banned_at = now(), ban_reason = 'sql ban' WHERE id = %d",
			bobID,
		),
	)
	for !h.state.databaseChangesRetry.waiting {
		databaseNotifyTestPump(&h, conn, peers[:], &messages, deadline, "expected a failed read")
	}
	assert(MainRouterState_isUserOnline(&h.state, bobID), "expected bob still connected")
	databaseDefaultRoomTestExec(
		conn,
		"put the table back",
		"ALTER TABLE room_access_roles_away RENAME TO room_access_roles",
	)
	for {
		MainRouterState_databaseChangesTick(&h.pm, &h.state, time.tick_now())
		_, _, isBanned, _ := accountChangesTestUserUpdates(messages[:], 1, bobID)
		if isBanned {
			break
		}
		databaseNotifyTestPump(&h, conn, peers[:], &messages, deadline, "expected bob banned")
	}
	ended := false
	for message in messages {
		if message.peerID == 2 && message.messageType == .ServerSessionEnded {
			payload: common.ServerSessionEndedPayload
			assert(cbor.unmarshal(message.payload, &payload) == nil, "expected its payload")
			ended = payload.kind == .Banned && payload.reason == "sql ban"
			delete(payload.reason)
		}
	}
	assert(ended, "expected bob told why his session ended")
	assert(!MainRouterState_isUserOnline(&h.state, bobID), "expected bob offline")
}
