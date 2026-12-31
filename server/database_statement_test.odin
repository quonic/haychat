package server

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "pg"

// A statement's limits (#291, database_statement.odin): the arithmetic, and which requests get
// longer. database_connection_test.odin has what happens to one that passes them.

@(test)
testDatabaseStatementTimeLeft :: proc(t: ^testing.T) {
	_ = t
	SECOND :: time.Second
	set, unset := true, false
	cases := []struct {
		limits:        DatabaseStatementLimits,
		statementTook: time.Duration,
		requestTook:   time.Duration,
		left:          time.Duration,
	} {
		// Without limits there is always time, whatever has passed.
		{{}, 1000 * SECOND, 1000 * SECOND, max(time.Duration)},
		{{statement = 60 * SECOND}, 0, 0, 60 * SECOND},
		{{statement = 60 * SECOND}, 60 * SECOND, 60 * SECOND, 0},
		{{statement = 60 * SECOND}, 61 * SECOND, 61 * SECOND, -SECOND},
		// Every statement has its own time, within the request's.
		{{statement = 60 * SECOND, request = 600 * SECOND}, 0, 300 * SECOND, 60 * SECOND},
		{{statement = 60 * SECOND, request = 600 * SECOND}, SECOND, 590 * SECOND, 10 * SECOND},
		{{statement = 60 * SECOND, request = 600 * SECOND}, 0, 600 * SECOND, 0},
		{{request = 600 * SECOND}, 0, 590 * SECOND, 10 * SECOND},
		// A stop comes first, also without limits.
		{{stop = &set}, 0, 0, 0},
		{{statement = 60 * SECOND, stop = &set}, 0, 0, 0},
		{{statement = 60 * SECOND, stop = &unset}, 0, 0, 60 * SECOND},
	}
	for c in cases {
		left := databaseStatementTimeLeft(c.limits, c.statementTook, c.requestTook)
		assert(left == c.left, fmt.tprintf("expected %v left of %v, got %v", c.left, c, left))
	}
}

// Requests that work through a room's messages or the server's files may spend the whole request's
// time on one statement; the rest may not, also those with several statements.
@(test)
testDatabaseRequestLimits :: proc(t: ^testing.T) {
	_ = t
	MINUTE :: time.Minute
	attachment :: proc(action: common.DatabaseAttachmentAction) -> common.DatabaseQueryRequest {
		return common.DatabaseAttachmentRequest{action = action}
	}
	cases := []struct {
		request:   common.DatabaseQueryRequest,
		statement: time.Duration,
	} {
		{common.DatabasePostRoomChatMessageRequest{}, MINUTE},
		{common.DatabaseRoomHistoryRequest{}, MINUTE},
		{common.DatabaseAdminUserRequest{action = .Ban}, MINUTE},
		{common.DatabaseAppendRoomLogRequest{}, MINUTE},
		{attachment(.Begin), MINUTE},
		{attachment(.DownloadCheck), MINUTE},
		{common.DatabaseDeleteRoomRequest{}, 10 * MINUTE},
		{common.DatabaseRoomLogRepairRequest{action = .Truncate}, 10 * MINUTE},
		{attachment(.Sweep), 10 * MINUTE},
		{attachment(.Known), MINUTE},
		{attachment(.TombstoneFiles), MINUTE},
		{attachment(.FilesDeleted), MINUTE},
		{attachment(.PruneRemovals), MINUTE},
		{common.DatabaseReportMessageRequest{}, MINUTE},
		{common.DatabaseSweepMessageReportsRequest{}, 10 * MINUTE},
	}
	for c in cases {
		limits := databaseRequestLimits(nil, c.request, MINUTE)
		assert(
			limits.statement == c.statement && limits.request == 10 * MINUTE,
			fmt.tprintf("expected %v for a %v, got %v", c.statement, c.request, limits),
		)
		none := databaseRequestLimits(nil, c.request, 0)
		assert(none.statement == 0 && none.request == 0, "expected no limit from none")
	}
}

// The log names the kind of request that was given up, never what a user wrote.
@(test)
testDatabaseAbandonedReasonKeepsTheContentOut :: proc(t: ^testing.T) {
	_ = t
	request: common.DatabaseQueryRequest = common.DatabasePostRoomChatMessageRequest {
		content = "a private word",
	}
	limits := databaseRequestLimits(nil, request, time.Minute)
	reason := databaseAbandonedReason(limits, request)
	defer delete(reason)
	assert(
		strings.contains(reason, "DatabasePostRoomChatMessageRequest within ") &&
		strings.contains(reason, DATABASE_STATEMENT_SECONDS_KEY) &&
		!strings.contains(reason, "private"),
		reason,
	)
}

// databaseExec answers as PQexec does, and the statements of a request share its time.
@(test)
testDatabaseExecAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseSQLTestOpen(t)
	expect :: proc(conn: pg.Conn, query: cstring, status: pg.Exec_Status, value: string) {
		result := databaseExec(conn, query)
		defer pg.clear(result)
		got := pg.n_tuples(result) > 0 ? string(cstring(pg.get_value(result, 0, 0))) : ""
		assert(
			pg.result_status(result) == status && got == value && pg.status(conn) == .Ok,
			fmt.tprintf("expected %v %q from %q, got %v", status, value, query, got),
		)
	}
	expect(conn, "SELECT 1; SELECT 2", .Tuples_OK, "2")
	expect(conn, "SELECT 1; SELECT 1/0; SELECT 3", .Fatal_Error, "")
	expect(conn, "", .Empty_Query, "")
	expect(conn, "SELECT 4", .Tuples_OK, "4")

	// Nobody here copies, so a COPY costs the connection instead of waiting for somebody who does.
	// A session that ends says why, and nothing about the socket it had.
	for query in ([]cstring {
			"COPY (SELECT generate_series(1, 100000)) TO STDOUT",
			"CREATE TEMPORARY TABLE copied (id INT); COPY copied FROM STDIN",
			"SELECT 1; SELECT pg_terminate_backend(pg_backend_pid()); SELECT 2",
		}) {
		lost := databaseSQLTestOpen(t)
		result := databaseExec(lost, query)
		defer pg.clear(result)
		line := databaseErrorLine(string(pg.error_message(lost)))
		defer delete(line)
		assert(
			pg.result_status(result) == .Fatal_Error &&
			pg.status(lost) == .Bad &&
			len(line) > 0 &&
			!strings.contains(line, "invalid socket"),
			fmt.tprintf(
				"%s: expected the connection given up, got %v %q",
				query,
				pg.result_status(result),
				line,
			),
		)
	}

	databaseStatementLimits = {
		conn      = conn,
		statement = time.Minute,
		request   = 700 * time.Millisecond,
		started   = time.tick_now(),
	}
	defer databaseStatementLimits = {}
	ran := 0
	for pg.status(conn) == .Ok {
		pg.clear(databaseExec(conn, "SELECT pg_sleep(0.2)"))
		ran += 1
		assert(ran < 10, "expected the request's time to end")
	}
	assert(databaseStatementLimits.expired, "expected the last statement given up")
}
