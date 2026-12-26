package server

import "../common"
import "core:fmt"
import "core:reflect"
import "core:sync"
import "core:sys/linux"
import "core:time"
import "pg"

// How the server runs a statement, and how long it waits for one (#291).
//
// - Every statement goes out with libpq's asynchronous calls and waits in poll(), never in PQexec
//   or PQexecParams: those wait without a limit for a PostgreSQL that is frozen while its host
//   still answers TCP (a stopped process or container, a disk that hangs). PostgreSQL's own
//   statement_timeout is no help there, because the frozen process would have to notice it.
// - The limits are the thread's, for the one connection it works on (databaseStatementLimits). A
//   connection without any waits as long as it takes: most tests', and, unless the server is
//   stopped, the worker's at the start, where the migrations run and main bounds everything else
//   (DATABASE_STARTUP_ACK_TIMEOUT).
// - A statement that passes its limit is abandoned: the socket is shut down, libpq reads its end
//   and PQstatus turns bad. From there it is a lost connection like any other
//   (database_connection.odin), and what is left of a transaction fails at once.
// - Nothing here may wait for PostgreSQL. PQcancel would: it connects and waits for the postmaster
//   to hang up. So would PQfinish with unsent data, which is why connections are nonblocking; on
//   one that was shut down it only closes. The next session ends the abandoned one instead.
// - Abandoned is not undone: PostgreSQL may read the statement when it thaws and carry it out. What
//   keeps that from surprising anyone is the server lock; see
//   docs/internals/server/database-connection.md.

// A request may take this many times HAYCHAT_DATABASE_STATEMENT_SECONDS in all, however many
// statements it is made of, and one of databaseRequestIsLong may spend all of it on one statement.
DATABASE_REQUEST_LIMIT_FACTOR :: 10

// One wait in poll(): it doubles from the first to the second while nothing comes. The end bounds
// how late a stop is seen. The start is short because poll() may not see everything: TLS hands
// data over in records, and libpq can leave the rest of a large one in its TLS library, where the
// socket has nothing to report. PostgreSQL ends an answer with a small record, but a pooler need
// not. So the connection is read after every wait, whatever poll() says.
DATABASE_WAIT_MIN_MS :: 1
DATABASE_WAIT_MAX_MS :: 100

DatabaseStatementLimits :: struct {
	conn:      pg.Conn, // the connection they are for; others have none
	statement: time.Duration, // for each statement; 0 for none
	request:   time.Duration, // for everything since started; 0 for none
	started:   time.Tick,
	stop:      ^bool, // once it is set, a waiting statement is abandoned; nil for none
	expired:   bool, // a statement was abandoned for its limit, or for stop
}

// This thread's. Set before a connection's statements and cleared after them.
@(thread_local)
databaseStatementLimits: DatabaseStatementLimits

// The SQLSTATE of the first statement of this request that PostgreSQL refused, for whoever has to
// know why a request of several statements failed (databaseExecuteUserIdentity,
// databaseStatementFailed): their helpers say only that one did. The first counts, because what
// comes after it in a transaction is refused for being after it (25P02). databaseExecuteRequest
// empties this, and so must whatever goes on with a request in spite of a refusal
// (databaseRoomLogLock).
@(thread_local)
databaseRefusedSQLState: [5]u8

@(private = "file")
databaseNoteRefusal :: proc(result: pg.Result) {
	if pg.result_status(result) == .Fatal_Error && databaseRefusedSQLState == {} {
		copy(databaseRefusedSQLState[:], string(pg.result_error_field(result, .SQL_State)))
	}
}

// How much longer a statement may take that has taken statementTook, in a request that has taken
// requestTook; 0 or less to abandon it.
databaseStatementTimeLeft :: proc(
	limits: DatabaseStatementLimits,
	statementTook, requestTook: time.Duration,
) -> time.Duration {
	left := max(time.Duration)
	if limits.stop != nil && sync.atomic_load(limits.stop) {
		return 0
	}
	if limits.statement > 0 {
		left = limits.statement - statementTook
	}
	if limits.request > 0 {
		left = min(left, limits.request - requestTook)
	}
	return left
}

// Whether a request's statements work through rows whose number has no bound: a room's messages
// (deleting it, or cutting its member log back, takes about 20 s for a million), the server's files
// or its closed reports. Everything else reads or changes a page, one message, or one account's or
// room's rows.
databaseRequestIsLong :: proc(request: common.DatabaseQueryRequest) -> bool {
	#partial switch r in request {
	case common.DatabaseDeleteRoomRequest,
	     common.DatabaseRoomLogRepairRequest,
	     common.DatabaseSweepMessageReportsRequest:
		return true
	case common.DatabaseAttachmentRequest:
		return r.action == .Sweep || r.action == .Known || r.action == .TombstoneFiles
	}
	return false
}

// The limits of one request on conn, from now. statementLimit is
// HAYCHAT_DATABASE_STATEMENT_SECONDS; 0 is none.
databaseRequestLimits :: proc(
	conn: pg.Conn,
	request: common.DatabaseQueryRequest,
	statementLimit: time.Duration,
) -> DatabaseStatementLimits {
	whole := statementLimit * DATABASE_REQUEST_LIMIT_FACTOR
	return {
		conn = conn,
		statement = databaseRequestIsLong(request) ? whole : statementLimit,
		request = whole,
		started = time.tick_now(),
	}
}

// Why the connection went, for the log, when the statement of a %v passed its limit after %v.
DATABASE_ABANDONED_REASON ::
	"PostgreSQL did not finish a %v within %v, so the server gave it up " +
	"(HAYCHAT_DATABASE_STATEMENT_SECONDS)"

// The same for a request. It names the kind of request and nothing in it. Owned.
databaseAbandonedReason :: proc(
	limits: DatabaseStatementLimits,
	request: common.DatabaseQueryRequest,
) -> string {
	return fmt.aprintf(
		DATABASE_ABANDONED_REASON,
		reflect.union_variant_typeid(request),
		time.duration_round(time.tick_since(limits.started), 100 * time.Millisecond),
	)
}

// Runs one statement with text parameters. As from PQexecParams, a nil result or a failed one says
// why in pg.error_message(conn), and the caller clears a result.
databaseExecParams :: proc(conn: pg.Conn, query: cstring, params: [][^]byte) -> pg.Result {
	pg.set_nonblocking(conn, true)
	start := time.tick_now()
	sent := pg.send_query_params(
		conn,
		query,
		i32(len(params)),
		nil,
		raw_data(params),
		nil,
		nil,
		.Text,
	)
	return sent ? databaseAwaitResult(conn, start) : nil
}

// Runs one or more statements without parameters and returns the last one's result, like PQexec.
databaseExec :: proc(conn: pg.Conn, query: cstring) -> pg.Result {
	pg.set_nonblocking(conn, true)
	start := time.tick_now()
	return pg.send_query(conn, query) ? databaseAwaitResult(conn, start) : nil
}

// The last result of the statement sent at start, as from PQexec, or of all of them.
databaseAwaitResult :: proc(conn: pg.Conn, start: time.Tick) -> pg.Result {
	last: pg.Result
	for {
		// Nothing more comes on a connection that is gone, but what had arrived is read to its
		// end: a result that looks good may not be the last, and the last one counts.
		if pg.status(conn) == .Ok && !databaseAwaitAnswer(conn, start) {
			databaseAbandonStatement(conn)
		}
		result := pg.get_result(conn)
		if result == nil {
			return last
		}
		pg.clear(last)
		last = result
		databaseNoteRefusal(result)
		#partial switch pg.result_status(result) {
		case .Copy_In, .Copy_Out, .Copy_Both:
			// Nothing here copies, and libpq would answer this until somebody did. Without a
			// connection it answers with a failure.
			databaseAbandonStatement(conn)
			pg.clear(last)
			return pg.get_result(conn)
		}
	}
}

// Waits until libpq can say more about the statement sent at start without waiting itself, which it
// also can once the connection is gone. false when the statement must be abandoned.
@(private = "file")
databaseAwaitAnswer :: proc(conn: pg.Conn, start: time.Tick) -> bool {
	waitMS := i64(DATABASE_WAIT_MIN_MS)
	for {
		unsent := pg.flush(conn) == .Would_Block
		if !pg.is_busy(conn) {
			return true
		}
		left := max(time.Duration)
		if databaseStatementLimits.conn == conn {
			left = databaseStatementTimeLeft(
				databaseStatementLimits,
				time.tick_since(start),
				time.tick_since(databaseStatementLimits.started),
			)
		}
		if left <= 0 {
			databaseStatementLimits.expired = true
			return false
		}
		fds := [1]linux.Poll_Fd{{fd = linux.Fd(pg.socket(conn)), events = {.IN}}}
		if unsent {
			fds[0].events += {.OUT}
		}
		// Rounded up: a wait of 0 would spin through the last millisecond.
		ready, pollErr := linux.poll(fds[:], i32(min(waitMS, i64(left / time.Millisecond) + 1)))
		if pollErr != nil && pollErr != .EINTR {
			fmt.eprintfln("[Database] Could not wait for PostgreSQL: poll() failed: %v", pollErr)
			return false
		}
		waitMS = ready > 0 ? DATABASE_WAIT_MIN_MS : min(waitMS * 2, DATABASE_WAIT_MAX_MS)
		// A failure leaves the connection bad, and libpq then has its answer.
		pg.consume_input(conn)
	}
}

@(private = "file")
databaseAbandonStatement :: proc(conn: pg.Conn) {
	linux.shutdown(linux.Fd(pg.socket(conn)), .RDWR)
	// What had arrived is read first; an answer that made it in time still counts.
	for pg.status(conn) == .Ok && pg.consume_input(conn) {}
}
