package server

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/linux"
import "core:testing"
import "core:time"
import "pg"

// What the server says of a statement PostgreSQL refused, against a migrated schema of its own
// (HAYCHAT_DATABASE_SQL_TEST=1): the log gets databaseResultErrorText, which must not hold the
// refused row that PostgreSQL's detail shows, and the client a sentence without a word of
// PostgreSQL's, whichever way the failure was noticed. And how often the log says it.

// An error that passes by itself is logged at most once a minute, with the number of those left
// out, because clients come back for it; none hides another one, and the rest are all logged.
@(test)
testPassingStatementErrorsDoNotFillTheLog :: proc(t: ^testing.T) {
	_ = t
	before := databasePassingErrorLines
	defer databasePassingErrorLines = before
	databasePassingErrorLines = {}
	start := time.tick_now()
	expect :: proc(sqlState: string, now: time.Tick, leftOut: int, write: bool) {
		state: [5]u8
		copy(state[:], sqlState)
		gotLeftOut, gotWrite := databaseStatementFailureLine(state, now)
		assert(
			gotLeftOut == leftOut && gotWrite == write,
			fmt.tprintf(
				"%q: expected %d %v, got %d %v",
				sqlState,
				leftOut,
				write,
				gotLeftOut,
				gotWrite,
			),
		)
	}
	expect("53100", start, 0, true)
	for _ in 0 ..< 500 {
		expect("53100", start, 0, false)
		expect("42P01", start, 0, true)
		expect("", start, 0, true)
	}
	expect("57014", start, 0, true)
	expect("57014", start, 0, false)
	later := time.tick_add(start, LOG_REPEATS_PAUSE)
	expect("53100", later, 500, true)
	expect("57014", later, 1, true)

	// More kinds at once than there are places: the one written longest ago is forgotten.
	latest := time.tick_add(later, time.Second)
	for index in 0 ..< len(databasePassingErrorLines) - 1 {
		expect(fmt.tprintf("5300%d", index), latest, 0, true)
	}
	expect("57014", latest, 0, false)
	expect("53100", latest, 0, true)
}

@(test)
testRefusedStatementsDoNotShowTheRowAgainstPostgreSQL :: proc(t: ^testing.T) {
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
		text := databaseResultErrorText(result)
		defer delete(text)
		for part in c.expected {
			assert(
				strings.contains(text, part),
				fmt.tprintf("%s: expected %q in %q", c.what, part, text),
			)
		}
		assert(
			(c.secret == "" || !strings.contains(text, c.secret)) &&
			!strings.contains(text, "DETAIL") &&
			!strings.contains(text, "\n"),
			fmt.tprintf("%s: expected no row in %q", c.what, text),
		)
		// The steps of a transaction ask the connection, which stands.
		for response in ([]common.DatabaseQueryResponse {
				databaseResultError(&result),
				databaseConnectionError(conn),
			}) {
			assert(
				!response.success && response.message == DATABASE_STATEMENT_FAILED_MESSAGE,
				fmt.tprintf("%s: expected nothing of PostgreSQL's in %v", c.what, response),
			)
			IPC__database_query_response_deinit(response)
		}
		databaseDefaultRoomTestExec(conn, "roll back", "ROLLBACK TO SAVEPOINT refused")
	}

	// The schema's own functions refuse with a sentence for whoever asked, and with nothing else.
	result := pg.exec(
		conn,
		"DO $$ BEGIN RAISE EXCEPTION 'There is no room for it' USING DETAIL = 'marmalade'; END $$",
	)
	defer pg.clear(result)
	response := databaseResultError(&result)
	defer IPC__database_query_response_deinit(response)
	assert(
		!response.success && response.message == "There is no room for it",
		fmt.tprintf("expected the sentence alone, got %v", response),
	)
}

// Runs request and returns what it wrote to the log, where only one line is expected. The runner
// writes there too, so there is no assertion while the log goes to a file. In the temporary
// allocator.
databaseErrorTestLogOf :: proc(
	conn: pg.Conn,
	request: common.DatabaseQueryRequest,
) -> (
	line: string,
	message: string,
) {
	log, file := databaseErrorTestLogStart()
	response := databaseExecuteRequest(conn, request)
	line = databaseErrorTestLogEnd(log, file)
	defer IPC__database_query_response_deinit(response)
	assert(!response.success, fmt.tprintf("expected %v to fail", request))
	return line, strings.clone(response.message, context.temp_allocator)
}

databaseErrorTestLogStart :: proc() -> (log, file: ^os.File) {
	fileErr: os.Error
	file, fileErr = os.create_temp_file("", "haychat_database_error_*")
	assert(fileErr == nil, "expected a temporary file for the log")
	log = os.stderr
	os.stderr = file
	return
}

// Gives the log back, and returns what the file has, which goes.
databaseErrorTestLogEnd :: proc(log, file: ^os.File) -> string {
	os.stderr = log
	path := strings.clone(os.name(file), context.temp_allocator)
	_ = os.close(file)
	defer os.remove(path)
	text, readErr := os.read_entire_file(path, context.temp_allocator)
	assert(readErr == nil, "expected the log to be read")
	return strings.trim_right(string(text), "\n")
}

// A step of a transaction that fails is read before the rollback, which empties libpq's error:
// the log says why, and the client that something in the database went wrong. Here PostgreSQL
// refuses the COMMIT itself. A failed step is in testRoomLogRepairAgainstPostgreSQL.
@(test)
testRefusedCommitIsLoggedAgainstPostgreSQL :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	// Not in a transaction, so that the ban's is one of its own.
	conn, _ := databaseMigrationTestOpen(t, "refused_commit")
	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:])
	admin := databaseAdminTestUser(conn, "alice")
	databaseAdminTestGrant(conn, admin)
	target := databaseAdminTestUser(conn, "bob")
	databaseDefaultRoomTestExec(
		conn,
		"refuse at the COMMIT",
		"CREATE FUNCTION refuse() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN " +
		"RAISE EXCEPTION 'refused at the end'; END $$; " +
		"CREATE CONSTRAINT TRIGGER refuse AFTER UPDATE ON users DEFERRABLE INITIALLY DEFERRED " +
		"FOR EACH ROW EXECUTE FUNCTION refuse()",
	)
	line, message := databaseErrorTestLogOf(
		conn,
		common.DatabaseAdminUserRequest {
			action = .Ban,
			actorUserId = admin,
			targetUserId = target,
			banned = true,
		},
	)
	assert(
		line == "[Database] A statement failed: ERROR: refused at the end" &&
		message == DATABASE_STATEMENT_FAILED_MESSAGE,
		fmt.tprintf("expected the reason in the log alone, got %q and %q", line, message),
	)
	assert(
		pg.transaction_status(conn) == .Idle &&
		databaseAdminTestValue(
			conn,
			fmt.tprintf("SELECT (banned_at IS NULL)::text FROM users WHERE id = %d", target),
		) ==
			"true",
		"expected nothing kept of the ban, and no transaction left open",
	)
}

// A statement whose session ended is not one that PostgreSQL refused, and the log does not say so:
// neither when PostgreSQL ends the session, during the statement or before it, nor when only the
// connection goes.
@(test)
testLostConnectionIsNoFailedStatementAgainstPostgreSQL :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	witness := databaseSQLTestOpen(t)
	End :: enum {
		During,
		Before,
		Connection,
	}
	for end in End {
		conn := databaseSQLTestOpen(t)
		query: cstring = "SELECT 1"
		switch end {
		case .During:
			query = "SELECT pg_terminate_backend(pg_backend_pid())"
		case .Before:
			databaseDefaultRoomTestExec(
				witness,
				"end the session",
				fmt.tprintf("SELECT pg_terminate_backend(%d, 20000)", pg.backend_pid(conn)),
			)
		case .Connection:
			linux.shutdown(linux.Fd(pg.socket(conn)), .RDWR)
		}
		log, file := databaseErrorTestLogStart()
		result := pg.exec(conn, query)
		response := databaseResultError(&result)
		line := databaseErrorTestLogEnd(log, file)
		pg.clear(result)
		IPC__database_query_response_deinit(response)
		assert(
			strings.has_prefix(
				line,
				"[Database] A statement got no answer: server closed the connection unexpectedly",
			) &&
			!strings.contains(line, "\n") &&
			pg.status(conn) != .Ok,
			fmt.tprintf("%v: expected a lost connection in the log, got %q", end, line),
		)
	}
}
