package server

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "pg"

// What the server says of a statement PostgreSQL refused (databaseResultErrorText), against a
// migrated schema of its own (HAYCHAT_DATABASE_SQL_TEST=1). That text reaches the client that asked
// and the log, and PostgreSQL's detail holds the refused row.

@(test)
testRefusedStatementsDoNotShowTheRow :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "database_error")
	user := databaseAdminTestUser(conn, "alice")
	invite := databaseAdminTestValue(
		conn,
		"INSERT INTO invites (code_hash, created_by_user_id, note, expires_at, max_uses, " +
		"room_id, restricted, skip_approval) VALUES (decode(repeat('ab', 32), 'hex'), NULL, " +
		"'', NULL, 1, NULL, false, false) RETURNING id::text",
	)
	Case :: struct {
		what:     string,
		sql:      string,
		// In PostgreSQL's whole message, and not in what the server says. Empty for one that has
		// no row to show.
		secret:   string,
		expected: []string,
	}
	SECRET :: "marmalade"
	cases := []Case {
		{
			"a report's text and key",
			fmt.tprintf(
				"INSERT INTO message_reports (room_id, sender_user_id, " +
				"original_client_message_id, client_message_id, message_at, version_at, " +
				"content, message_key, reason) VALUES (1, %d, decode(repeat('01', 16), 'hex'), " +
				"decode(repeat('01', 16), 'hex'), now(), now(), 'marmalade', " +
				"decode(repeat('5a', 32), 'hex'), '')",
				user,
			),
			SECRET,
			{"SQLSTATE 23514", "constraint message_reports_evidence"},
		},
		{
			"a report's key",
			fmt.tprintf(
				"INSERT INTO message_reports (room_id, sender_user_id, " +
				"original_client_message_id, client_message_id, message_at, version_at, " +
				"content, sealed, message_key, reason) VALUES (1, %d, '\\x01', '\\x01', " +
				"now(), now(), '', '\\x01', decode(repeat('5a', 32), 'hex'), '')",
				user,
			),
			"5a5a5a5a",
			{"SQLSTATE 23514", "constraint message_reports_client_message_id_size"},
		},
		{
			"a sealed direct message",
			fmt.tprintf(
				"INSERT INTO direct_messages (sender_user_id, recipient_user_id, content, " +
				"envelope, client_message_id) VALUES (%d, %d, '', " +
				"decode(repeat('5a', 40), 'hex'), '\\x01')",
				user,
				user,
			),
			"5a5a5a5a",
			{"SQLSTATE 23514", "constraint direct_messages_"},
		},
		{
			"the reason of a sign-up",
			fmt.tprintf(
				"INSERT INTO registration_requests (public_key, nickname, reason, invite_id, " +
				"status) VALUES (decode(repeat('01', 32), 'hex'), 'bob', 'marmalade', %s, 9)",
				invite,
			),
			SECRET,
			{"SQLSTATE 23514", "constraint registration_requests_status_check"},
		},
		{
			"the hash of an invite code",
			"INSERT INTO invites (code_hash, created_by_user_id, note, expires_at, max_uses, " +
			"room_id, restricted, skip_approval) VALUES (decode(repeat('ab', 32), 'hex'), NULL, " +
			"'', NULL, 1, NULL, false, false)",
			"abababab",
			{"SQLSTATE 23505", "constraint invites_code_hash_unique"},
		},
		{"no constraint", "SELECT 1 / 0", "", {"division by zero (SQLSTATE 22012)"}},
	}
	for c in cases {
		databaseDefaultRoomTestExec(conn, "savepoint", "SAVEPOINT refused")
		result := pg.exec(conn, fmt.ctprintf("%s", c.sql))
		defer pg.clear(result)
		assert(pg.result_status(result) == .Fatal_Error, fmt.tprintf("%s: accepted", c.what))
		whole := string(pg.result_error_message(result))
		assert(
			strings.contains(whole, c.secret),
			fmt.tprintf("%s: expected PostgreSQL to show the row, got %s", c.what, whole),
		)
		response := databaseResultError(&result)
		defer IPC__database_query_response_deinit(response)
		for part in c.expected {
			assert(
				strings.contains(response.message, part),
				fmt.tprintf("%s: expected %q in %q", c.what, part, response.message),
			)
		}
		assert(
			(c.secret == "" || !strings.contains(response.message, c.secret)) &&
			!strings.contains(response.message, "DETAIL") &&
			!strings.contains(response.message, "\n"),
			fmt.tprintf("%s: expected no row in %q", c.what, response.message),
		)
		databaseDefaultRoomTestExec(conn, "roll back", "ROLLBACK TO SAVEPOINT refused")
	}
}
