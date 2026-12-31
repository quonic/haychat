package server

import "../common"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:sys/linux"
import "core:thread"
import "core:time"
import "pg"

// The database worker's connection: the lock that keeps a second server off the database (#74),
// and what happens when the connection is lost (#276).
//
// - One server per database. The router keeps state no other process hears of (who is
//   connected, restricted accounts, voice, upload windows), so two servers on one database
//   would each serve half a chat. The worker's session holds the advisory lock
//   DATABASE_SERVER_LOCK_KEY from before the migrations until it ends. PostgreSQL gives it back
//   by itself when the session ends, however it ends, so a crash leaves nothing to clean up.
//   Advisory locks belong to one database: servers on different databases of one cluster do not
//   meet, and nothing but the server takes this one (deploy/sql, psql and pg_dump go on working).
//   A pooler that shares sessions between clients (PgBouncer in transaction or statement mode)
//   breaks both this and LISTEN; docs/server-configuration.md says so.
// - A lost connection is noticed by its state, never by an error's text: PQstatus after each
//   statement, and before each statement and on every idle pass one poll() of the socket that
//   does not wait (databaseConnectionAlive). None of it asks the server anything.
// - While there is no connection every request is refused at once (DATABASE_UNAVAILABLE_MESSAGE),
//   through the refusal the request has anyway. A request that was running when the connection
//   went is refused with DATABASE_ANSWER_LOST_MESSAGE: PostgreSQL may or may not have committed
//   it, and nothing here ever runs it again. The worker runs one request at a time, so that is
//   one request per outage.
// - A database host that goes silent has not closed the connection. The statement under way
//   waits, and every later request behind it, until TCP gives the connection up, about 30 s after
//   the last sign of life (DATABASE_CONNECTION_OPTIONS). While the host still answers TCP and
//   only PostgreSQL does not, the statement's own limit ends it (#291, database_statement.odin).
// - DatabaseReopener opens the next connection on a thread of its own, so a connect that takes
//   its whole timeout delays no refusal. Before the worker gets the connection it holds the
//   server lock again and the database is the one from before at this server's schema version
//   (databaseReopenDecide). If another server has taken the lock and keeps it, or the database is
//   not the same any more, this server must not go on: it stops with a line that says why and
//   exits non-zero, and its service manager starts it again the ordinary way.
// - A session this server lost can keep the lock for minutes, when PostgreSQL cannot end it (a disk
//   that hangs). There is no second server then, and a new start would find the same session, so
//   the server stays: its clients and voice calls go on, requests are refused, and it waits.
// - The router hears of both (DatabaseConnectionChanged) and, once the connection is back, reads
//   again what it keeps in memory (router_database_connection.odin).

// "HayChat" and 2; the migration lock is the same with 1 (DATABASE_MIGRATION_LOCK_KEY). Never
// change it: two servers that disagree on the key do not see each other.
DATABASE_SERVER_LOCK_KEY :: i64(0x4861_7943_6861_7402)

// How often a taken server lock is tried again, and for how long. At start it only has to
// outlast a stopping server whose connection PostgreSQL has not seen end yet. After an outage it
// must outlast a session the network cut off, which PostgreSQL ends after
// DATABASE_SESSION_KEEPALIVE_SQL's 30 s.
DATABASE_SERVER_LOCK_RETRY :: 500 * time.Millisecond
DATABASE_SERVER_LOCK_START_WAIT :: 10 * time.Second
DATABASE_SERVER_LOCK_REOPEN_WAIT :: 60 * time.Second

// The pause between attempts to open the connection again; the first attempt has none.
DATABASE_REOPEN_PAUSE_MIN :: 500 * time.Millisecond
DATABASE_REOPEN_PAUSE_MAX :: 10 * time.Second

// What clients are told of a request that never reached the database, and of one whose answer was
// lost with the connection, or because the server is stopping (databaseAnswerLostMessage).
DATABASE_UNAVAILABLE_MESSAGE ::
	"The server cannot reach its database right now; try again in a moment"
DATABASE_ANSWER_LOST_MESSAGE ::
	"The server lost its database connection before it knew whether this worked; " +
	"check before you try again"
DATABASE_ANSWER_LOST_STOPPING_MESSAGE ::
	"The server is stopping and does not know whether this worked; check before you try again"

// Whether a request failed because the connection was away or went, and not because of what
// PostgreSQL said to its statement, which it would say again.
databaseFailedByOutage :: proc(response: common.DatabaseQueryResponse) -> bool {
	return(
		!response.success &&
		(response.message == DATABASE_UNAVAILABLE_MESSAGE ||
				response.message == DATABASE_ANSWER_LOST_MESSAGE) \
	)
}

// What a refusal that never shows a statement's own error says: the outage when there was one,
// other otherwise. Borrowed from response or other.
databaseOutageMessage :: proc(response: common.DatabaseQueryResponse, other: string) -> string {
	return databaseFailedByOutage(response) ? response.message : other
}

// Whether a statement PostgreSQL refused with this SQLSTATE may work the next time without
// anybody doing something about it (#328), by its class: 40 a transaction rolled back in favour of
// another (a deadlock), 53 PostgreSQL is short of something (disk space, memory, connections),
// 57 somebody or a limit of PostgreSQL's own ended it. PostgreSQL has undone the statement then,
// so that asking again does nothing twice.
databaseErrorIsPassing :: proc(sqlState: string) -> bool {
	if len(sqlState) != 5 {
		return false
	}
	switch sqlState[:2] {
	case "40", "53", "57":
		return true
	}
	return false
}

// libpq's side of a connection whose peer went away without a word: given up 30 s after the last
// sign of life, idle or not. application_name names the server's sessions in pg_stat_activity.
DATABASE_CONNECTION_OPTIONS ::
	"application_name=haychat-server keepalives=1 keepalives_idle=15 keepalives_interval=5 " +
	"keepalives_count=3 tcp_user_timeout=30000"

// PostgreSQL's side of the same: a session whose server vanished ends, and gives the server lock
// back, after 30 s instead of the kernel's two hours. No effect on a Unix socket.
DATABASE_SESSION_KEEPALIVE_SQL ::
	"SET tcp_keepalives_idle = 15; SET tcp_keepalives_interval = 5; " +
	"SET tcp_keepalives_count = 3; SET tcp_user_timeout = 30000"

// Database worker -> main: the main connection was lost, or is back, holds the server lock and
// was checked. Sent before the first answer that follows from it.
DatabaseConnectionChanged :: struct {
	connected: bool,
}

// Database worker -> main: the server must not go on with this database; error (owned) says
// why. Requests are refused until main shuts down.
DatabaseConnectionFailed :: struct {
	error: string,
}

// text on one line, its runs of white space folded: libpq's messages have several. Asked for the
// rest of an answer when the connection has gone, libpq adds that there is no socket to what it
// said of the loss, which is left out. Owned.
databaseErrorLine :: proc(text: string) -> string {
	fields := strings.fields(strings.trim_suffix(strings.trim_space(text), "\ninvalid socket"))
	defer delete(fields)
	return strings.join(fields, " ")
}

// Sleeps for duration in short steps; false once stop is set.
@(private = "file")
databaseSleepUnlessStopped :: proc(stop: ^bool, duration: time.Duration) -> bool {
	start := time.tick_now()
	for {
		if sync.atomic_load(stop) {
			return false
		}
		left := duration - time.tick_since(start)
		if left <= 0 {
			return true
		}
		time.sleep(min(left, 50 * time.Millisecond))
	}
}

// ── The server lock ───────────────────────────────────────────────

DATABASE_SERVER_LOCK_SQL :: "SELECT pg_try_advisory_lock($1::bigint)::text"

// When the session of a pg_stat_activity row began, which tells it from another one that got its
// process ID. No setting of a session changes the text.
@(private = "file")
DATABASE_BACKEND_START_SQL :: "extract(epoch FROM backend_start)::text"

// Who holds the lock $1 in this database: the process ID, two columns for the operator, and
// DATABASE_BACKEND_START_SQL. pg_locks shows a bigint key as its two halves.
DATABASE_SERVER_LOCK_HOLDER_SQL ::
	"SELECT l.pid::text, COALESCE(host(a.client_addr), 'a local socket'), " +
	"COALESCE(date_trunc('second', a.backend_start)::text, 'an unknown time'), " +
	DATABASE_BACKEND_START_SQL +
	" FROM pg_locks l LEFT JOIN pg_stat_activity a ON a.pid = l.pid " +
	"WHERE l.locktype = 'advisory' AND l.granted AND l.objsubid = 1 " +
	"AND l.database = (SELECT oid FROM pg_database WHERE datname = current_database()) " +
	"AND l.classid::bigint = (($1::bigint >> 32) & 4294967295) " +
	"AND l.objid::bigint = ($1::bigint & 4294967295)"

DatabaseServerLockStep :: enum {
	Held, // the lock is this session's
	Wait, // try again after DATABASE_SERVER_LOCK_RETRY
	GiveUp, // another session has held it for the whole wait
}

// What one attempt means, waited after the first.
databaseServerLockStep :: proc(
	taken: bool,
	waited, limit: time.Duration,
) -> DatabaseServerLockStep {
	if taken {
		return .Held
	}
	return waited >= limit ? .GiveUp : .Wait
}

// The session that holds the server lock.
DatabaseServerLockHolder :: struct {
	// "PostgreSQL session 123 from 10.0.0.2 since 2026-12-24 10:00:00+00"; owned. Empty when
	// nobody holds the lock any more, or PostgreSQL would not say.
	session: string,
	// A session this server lost with its connection, which PostgreSQL has not ended yet.
	own:     bool,
}

DatabaseServerLockOutcome :: enum {
	Held,
	Refused, // another session kept it; holder names it
	Failed, // the statement or the connection failed; detail says why
	Stopped, // stop was set while it waited
}

// Takes the server lock key for conn's session, trying for at most limit while another session
// holds it. lost are the sessions this server lost: one of them may hold the lock still. detail
// and holder are owned.
databaseTakeServerLock :: proc(
	conn: pg.Conn,
	key: i64,
	limit: time.Duration,
	stop: ^bool,
	lost: []DatabaseSession = nil,
) -> (
	outcome: DatabaseServerLockOutcome,
	holder: DatabaseServerLockHolder,
	detail: string,
) {
	keyParam := fmt.caprintf("%d", key)
	defer delete(keyParam)
	params := [1][^]byte{transmute([^]byte)keyParam}
	start := time.tick_now()
	waiting := false
	for {
		result := databaseExecParams(conn, DATABASE_SERVER_LOCK_SQL, params[:])
		if result == nil || pg.result_status(result) != .Tuples_OK {
			detail = databaseErrorLine(string(pg.error_message(conn)))
			pg.clear(result)
			return .Failed, {}, detail
		}
		taken := databaseGetBool(result, 0, 0)
		pg.clear(result)
		switch databaseServerLockStep(taken, time.tick_since(start), limit) {
		case .Held:
			return .Held, {}, ""
		case .GiveUp:
			return .Refused, databaseServerLockHolder(conn, keyParam, lost), ""
		case .Wait:
		}
		if !waiting {
			current := databaseServerLockHolder(conn, keyParam, lost)
			defer delete(current.session)
			// Without a holder the lock was given back since: the next attempt takes it, and
			// there is nothing to report.
			if len(current.session) > 0 {
				waiting = true
				line := databaseServerLockWaitLine(current, limit)
				defer delete(line)
				fmt.println(line)
			}
		}
		if !databaseSleepUnlessStopped(stop, DATABASE_SERVER_LOCK_RETRY) {
			return .Stopped, {}, ""
		}
	}
}

databaseServerLockHolder :: proc(
	conn: pg.Conn,
	keyParam: cstring,
	lost: []DatabaseSession,
) -> (
	holder: DatabaseServerLockHolder,
) {
	params := [?][^]byte{transmute([^]byte)keyParam}
	result := databaseExecParams(conn, DATABASE_SERVER_LOCK_HOLDER_SQL, params[:])
	defer pg.clear(result)
	if result == nil || pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) == 0 {
		return {}
	}
	holder.session = fmt.aprintf(
		"PostgreSQL session %s from %s since %s",
		cstring(pg.get_value(result, 0, 0)),
		cstring(pg.get_value(result, 0, 1)),
		cstring(pg.get_value(result, 0, 2)),
	)
	backendPID := databaseGetIntOrZero(result, 0, 0)
	backendStart := databaseGetText(result, 0, 3)
	defer delete(backendStart)
	for session in lost {
		if len(backendStart) > 0 &&
		   session.backendPID == backendPID &&
		   session.backendStart == backendStart {
			holder.own = true
		}
	}
	return holder
}

// The log line of a server that waits for the lock. Owned.
databaseServerLockWaitLine :: proc(
	holder: DatabaseServerLockHolder,
	limit: time.Duration,
) -> string {
	if holder.own {
		return fmt.aprintf(
			"[Database] The session this server lost still holds the server lock (%s); waiting " +
			"for PostgreSQL to end it. If it does not, restart PostgreSQL",
			holder.session,
		)
	}
	return fmt.aprintf(
		"[Database] Another HayChat server uses this database, or PostgreSQL has not ended the " +
		"session of one that stopped (%s); waiting up to %v",
		holder.session,
		limit,
	)
}

// Why a server that found the lock taken does not start, or go on. Which of the two it is, only
// the operator can tell: a server that stopped leaves the same session as one that runs. Owned.
databaseServerLockRefusal :: proc(
	config: ServerConfig,
	holder: DatabaseServerLockHolder,
) -> string {
	return fmt.aprintf(
		"another HayChat server is running on the database %s@%s:%d/%s, or PostgreSQL has not " +
		"ended the session of one that stopped (%s); a database serves one server at a time, so " +
		"stop the other one first, or restart PostgreSQL if there is none",
		config.databaseUser,
		config.databaseURL,
		config.databasePort,
		config.databaseName,
		len(holder.session) > 0 ? holder.session : "PostgreSQL did not name it",
	)
}

// ── The session ───────────────────────────────────────────────────

// The worker's session, and which database it is in.
DatabaseSession :: struct {
	backendPID:   int,
	backendStart: string, // DATABASE_BACKEND_START_SQL; owned
	// The cluster and the database in it: another cluster, or a database dropped and made again
	// under the same name, differs. Owned.
	database:     string,
	inRecovery:   bool, // a standby, which takes no writes
}

DatabaseSession_deinit :: proc(session: ^DatabaseSession) {
	delete(session.backendStart)
	delete(session.database)
	session^ = {}
}

@(private = "file")
DATABASE_SESSION_COLUMNS_SQL ::
	"SELECT pg_backend_pid()::text, COALESCE((SELECT " +
	DATABASE_BACKEND_START_SQL +
	" FROM pg_stat_activity WHERE pid = pg_backend_pid()), ''), pg_is_in_recovery()::text, " +
	"(SELECT oid::text FROM pg_database WHERE datname = current_database())"
DATABASE_SESSION_SQL ::
	DATABASE_SESSION_COLUMNS_SQL +
	" || '/' || (SELECT system_identifier::text FROM pg_control_system())"
// For a cluster that keeps pg_control_system() from the server's role: the database alone.
DATABASE_SESSION_WITHOUT_CLUSTER_SQL :: DATABASE_SESSION_COLUMNS_SQL

databaseReadSession :: proc(conn: pg.Conn) -> (session: DatabaseSession, err: string) {
	result := databaseExec(conn, DATABASE_SESSION_SQL)
	if pg.result_status(result) != .Tuples_OK && pg.status(conn) == .Ok {
		pg.clear(result)
		result = databaseExec(conn, DATABASE_SESSION_WITHOUT_CLUSTER_SQL)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return {}, databaseErrorLine(string(pg.error_message(conn)))
	}
	session.backendPID = databaseGetIntOrZero(result, 0, 0)
	session.backendStart = databaseGetText(result, 0, 1)
	session.inRecovery = databaseGetBool(result, 0, 2)
	session.database = databaseGetText(result, 0, 3)
	return session, ""
}

// The session $1 that started at $2: a process ID alone may be another session's by now. A row
// means that PostgreSQL still has it. It never ends the session that asks.
DATABASE_END_SESSION_SQL ::
	"SELECT CASE WHEN pid <> pg_backend_pid() THEN pg_terminate_backend(pid) END " +
	"FROM pg_stat_activity WHERE pid = $1::integer AND " +
	DATABASE_BACKEND_START_SQL +
	" = $2"

// Ends a lost session if PostgreSQL still has it: when only the network failed, it holds the
// server lock until its keepalives give up. gone when PostgreSQL has it no more; a failure tells
// nothing, and is no matter: the wait for the lock covers it.
databaseEndSession :: proc(conn: pg.Conn, session: DatabaseSession) -> (gone: bool) {
	if session.backendPID <= 0 || len(session.backendStart) == 0 {
		return true
	}
	pidParam := databaseIntParam(session.backendPID)
	defer delete(pidParam)
	startParam := strings.clone_to_cstring(session.backendStart)
	defer delete(startParam)
	params := [?][^]byte{transmute([^]byte)pidParam, transmute([^]byte)startParam}
	result := databaseExecParams(conn, DATABASE_END_SESSION_SQL, params[:])
	defer pg.clear(result)
	return pg.result_status(result) == .Tuples_OK && pg.n_tuples(result) == 0
}

// Whether the connection still stands, without a round trip: an idle connection's socket has
// nothing to read until PostgreSQL ends it, and the end is then read here. Notices are read past.
databaseConnectionAlive :: proc(conn: pg.Conn) -> bool {
	// A session that is ended sends its reason first and closes after, so one read is not enough;
	// the bound only keeps a peer that never stops talking from holding the worker.
	for _ in 0 ..< 8 {
		socket := pg.socket(conn)
		if socket < 0 {
			return false
		}
		fds := [1]linux.Poll_Fd{{fd = linux.Fd(socket), events = {.IN}}}
		ready, pollErr := linux.poll(fds[:], 0)
		if pollErr != nil || ready == 0 {
			break
		}
		if !pg.consume_input(conn) {
			return false
		}
	}
	return pg.status(conn) == .Ok
}

// ── Opening the connection again ──────────────────────────────────

// The pause before the next attempt, after failures of them in a row.
databaseReopenPause :: proc(failures: int) -> time.Duration {
	pause: time.Duration = 0
	for attempt in 0 ..< failures {
		pause = attempt == 0 ? DATABASE_REOPEN_PAUSE_MIN : pause * 2
		if pause >= DATABASE_REOPEN_PAUSE_MAX {
			return DATABASE_REOPEN_PAUSE_MAX
		}
	}
	return pause
}

DatabaseReopenStep :: enum {
	Ready, // the worker may use the connection
	Retry, // not now: close it and try again later
	Stop, // this server must not go on with this database
}

// What a session that holds the server lock again found: the same database at this server's
// schema version (newest), or not. A server that kept its sessions on another database would
// act for the wrong accounts, and one below a newer schema would write rows the newer server
// does not expect; a start checks or migrates both. reason (owned) explains Stop.
databaseReopenDecide :: proc(
	previous, current: DatabaseSession,
	schema: DatabaseMigrationState,
	newest: int,
) -> (
	step: DatabaseReopenStep,
	reason: string,
) {
	// A standby during a failover: it becomes the primary, or the address moves to it.
	if current.inRecovery {
		return .Retry, ""
	}
	if current.database != previous.database {
		return .Stop, strings.clone(
			"another database answers at the same address since the connection was lost",
		)
	}
	if schema.recordedVersion != newest || schema.recordedCount != newest {
		return .Stop, fmt.aprintf(
			"the database schema changed while the connection was lost: version %d, and this " +
			"server needs %d",
			schema.recordedVersion,
			newest,
		)
	}
	return .Ready, ""
}

// Opens the worker's next connection on a thread of its own. The worker owns it
// (databaseReopenerStart, databaseReopenerStop); the fields after done are the thread's until it
// sets done, then the worker's.
DatabaseReopener :: struct {
	config:   ^ServerConfig,
	lockKey:  i64,
	lockWait: time.Duration,
	previous: DatabaseSession, // the lost session, taken over from the worker
	// Every session PostgreSQL may still have and this server does not: previous, and those of
	// attempts that were given up. Only their process ID and start.
	lost:     [dynamic]DatabaseSession,
	stop:     bool,
	thread:   ^thread.Thread,
	done:     bool,
	conn:     pg.Conn, // nil when the server must stop, or stop was set
	session:  DatabaseSession,
	failure:  string, // why the server must stop; owned
}

@(private = "file")
databaseReopenerRun :: proc(reopener: ^DatabaseReopener) {
	defer sync.atomic_store(&reopener.done, true)
	for failures := 0; databaseSleepUnlessStopped(&reopener.stop, databaseReopenPause(failures)); {
		conn, openErr := databaseOpenRuntimeConnection(reopener.config^)
		delete(openErr)
		if conn == nil {
			failures += 1
			continue
		}
		session, step, reason := databaseReopenCheck(conn, reopener)
		if step == .Ready {
			reopener.conn = conn
			reopener.session = session
			return
		}
		DatabaseSession_deinit(&session)
		pg.finish(conn)
		if step == .Stop {
			reopener.failure = reason
			return
		}
		failures += 1
	}
}

// Takes the server lock for a new connection. While a session this server lost holds it, no other
// server does, so the wait for that one has no limit; each round asks PostgreSQL again to end it
// and logs that it waits. reason (owned) explains Refused and Failed.
@(private = "file")
databaseReopenTakeLock :: proc(
	conn: pg.Conn,
	reopener: ^DatabaseReopener,
) -> (
	outcome: DatabaseServerLockOutcome,
	reason: string,
) {
	unnamed := 0
	for {
		#reverse for &session, index in reopener.lost {
			if databaseEndSession(conn, session) {
				DatabaseSession_deinit(&session)
				unordered_remove(&reopener.lost, index)
			}
		}
		holder: DatabaseServerLockHolder
		outcome, holder, reason = databaseTakeServerLock(
			conn,
			reopener.lockKey,
			reopener.lockWait,
			&reopener.stop,
			reopener.lost[:],
		)
		defer delete(holder.session)
		if outcome != .Refused {
			return outcome, reason
		}
		// Nobody named: the lock was given back just then, or the connection went. Not twice.
		unnamed = len(holder.session) == 0 ? unnamed + 1 : 0
		if !holder.own && unnamed != 1 {
			return .Refused, databaseServerLockRefusal(reopener.config^, holder)
		}
	}
}

// Takes the server lock for a new connection, before it uses the database, and checks what it
// finds.
@(private = "file")
databaseReopenCheck :: proc(
	conn: pg.Conn,
	reopener: ^DatabaseReopener,
) -> (
	session: DatabaseSession,
	step: DatabaseReopenStep,
	reason: string,
) {
	// PostgreSQL may freeze again right here, and whoever stops the server must not wait for it.
	databaseStatementLimits = {
		conn      = conn,
		statement = reopener.config.databaseStatementLimit,
		stop      = &reopener.stop,
	}
	defer databaseStatementLimits = {}
	databaseSessionKeepalive(conn)
	sessionErr: string
	session, sessionErr = databaseReadSession(conn)
	if len(sessionErr) > 0 {
		return databaseReopenFailed(conn, sessionErr)
	}
	// Before it takes the lock: if PostgreSQL stops answering from here on, this session is given
	// up as well, and the next attempt must know it for the server's own.
	append(
		&reopener.lost,
		DatabaseSession {
			backendPID = session.backendPID,
			backendStart = strings.clone(session.backendStart),
		},
	)
	if outcome, reason := databaseReopenTakeLock(conn, reopener); outcome != .Held {
		DatabaseSession_deinit(&session)
		#partial switch outcome {
		case .Refused:
			return {}, .Stop, reason
		case .Failed:
			return databaseReopenFailed(conn, reason)
		}
		return {}, .Retry, ""
	}
	schemaErr: string
	schema: DatabaseMigrationState
	schema, schemaErr = databaseMigrationReadState(conn)
	if len(schemaErr) > 0 {
		DatabaseSession_deinit(&session)
		return databaseReopenFailed(conn, schemaErr)
	}
	step, reason = databaseReopenDecide(
		reopener.previous,
		session,
		schema,
		len(DATABASE_MIGRATIONS),
	)
	return session, step, reason
}

// A check that failed because the connection went again is tried again. Any other failure (a
// schema that is gone, a role without its rights) needs a start, which names it. Takes detail over.
@(private = "file")
databaseReopenFailed :: proc(
	conn: pg.Conn,
	detail: string,
) -> (
	DatabaseSession,
	DatabaseReopenStep,
	string,
) {
	defer delete(detail)
	if pg.status(conn) != .Ok {
		return {}, .Retry, ""
	}
	line := databaseErrorLine(detail)
	defer delete(line)
	return {}, .Stop, fmt.aprintf("could not check the database after reconnecting: %s", line)
}

@(private = "file")
databaseReopenerStart :: proc(worker: ^DatabaseWorker) -> ^DatabaseReopener {
	reopener := new(DatabaseReopener)
	reopener.config = worker.config
	reopener.lockKey = worker.lockKey
	reopener.lockWait = worker.lockWait
	reopener.previous = worker.session
	worker.session = {}
	append(
		&reopener.lost,
		DatabaseSession {
			backendPID = reopener.previous.backendPID,
			backendStart = strings.clone(reopener.previous.backendStart),
		},
	)
	// The caller's context, so what the thread allocates is freed with the same allocator; it
	// never uses the temporary allocator.
	reopener.thread = thread.create_and_start_with_poly_data(
		reopener,
		databaseReopenerRun,
		context,
	)
	if reopener.thread == nil {
		DatabaseReopener_deinit(reopener)
		free(reopener)
		return nil
	}
	return reopener
}

@(private = "file")
DatabaseReopener_deinit :: proc(reopener: ^DatabaseReopener) {
	DatabaseSession_deinit(&reopener.session)
	DatabaseSession_deinit(&reopener.previous)
	for &session in reopener.lost {
		DatabaseSession_deinit(&session)
	}
	delete(reopener.lost)
	delete(reopener.failure)
}

// Joins the thread (within the connect timeout while it is connecting) and frees the reopener
// with whatever the worker did not take.
@(private = "file")
databaseReopenerStop :: proc(reopener: ^DatabaseReopener) {
	sync.atomic_store(&reopener.stop, true)
	thread.join(reopener.thread)
	thread.destroy(reopener.thread)
	if reopener.conn != nil {
		pg.finish(reopener.conn)
	}
	DatabaseReopener_deinit(reopener)
	free(reopener)
}

// ── The worker ────────────────────────────────────────────────────

// The database worker thread's state.
DatabaseWorker :: struct {
	config:      ^ServerConfig,
	ipcEndpoint: IPC_Endpoint,
	lockKey:     i64,
	lockWait:    time.Duration, // how long a reopened connection waits for the server lock
	migrations:  []DatabaseMigration,
	conn:        pg.Conn, // nil while there is none
	session:     DatabaseSession, // conn's
	lostAt:      time.Tick,
	reopener:    ^DatabaseReopener, // while conn is nil, unless failed
	failed:      bool, // the server must stop; refuse everything until it does
}

DatabaseWorker_init :: proc(config: ^ServerConfig, ipcEndpoint: IPC_Endpoint) -> DatabaseWorker {
	return DatabaseWorker {
		config = config,
		ipcEndpoint = ipcEndpoint,
		lockKey = DATABASE_SERVER_LOCK_KEY,
		lockWait = DATABASE_SERVER_LOCK_REOPEN_WAIT,
		migrations = DATABASE_MIGRATIONS[:],
	}
}

DatabaseWorker_deinit :: proc(worker: ^DatabaseWorker) {
	if worker.reopener != nil {
		databaseReopenerStop(worker.reopener)
	}
	if worker.conn != nil {
		pg.finish(worker.conn)
	}
	DatabaseSession_deinit(&worker.session)
	worker^ = {}
}

// The settings are a safety net: a server that refuses them (none known) still works.
databaseSessionKeepalive :: proc(conn: pg.Conn) {
	pg.clear(databaseExec(conn, DATABASE_SESSION_KEEPALIVE_SQL))
}

// The worker's start: connects, takes the server lock before it reads or changes anything, brings
// the schema up to date and makes sure of the default room. Returns why it could not (owned),
// which becomes a [Startup] error in main. stop ends the wait for the lock.
databaseWorkerStart :: proc(worker: ^DatabaseWorker, stop: ^bool) -> string {
	conn, openErr := databaseOpenRuntimeConnection(worker.config^)
	if len(openErr) > 0 {
		return openErr
	}
	worker.conn = conn
	// No statement has a limit here, the migrations least of all (#327), but a stop ends each.
	databaseStatementLimits = {
		conn = conn,
		stop = stop,
	}
	defer databaseStatementLimits = {}
	databaseSessionKeepalive(conn)
	lockOutcome, lockHolder, lockDetail := databaseTakeServerLock(
		conn,
		worker.lockKey,
		DATABASE_SERVER_LOCK_START_WAIT,
		stop,
	)
	defer delete(lockHolder.session)
	defer delete(lockDetail)
	switch lockOutcome {
	case .Held:
	case .Refused:
		return databaseServerLockRefusal(worker.config^, lockHolder)
	case .Failed:
		return fmt.aprintf("could not take the database's server lock: %s", lockDetail)
	case .Stopped:
		return strings.clone("stopped while waiting for the database's server lock")
	}

	// Migrations run before anything else reads the schema. A refusal leaves the database as it
	// was.
	_, schemaErr := databaseMigrateSchema(conn, worker.migrations, worker.ipcEndpoint)
	if len(schemaErr) > 0 {
		return schemaErr
	}
	// Before readiness, so the first client to connect already finds #general.
	defaultRoomID, defaultRoomErr := databaseEnsureDefaultRoom(conn)
	if len(defaultRoomErr) > 0 {
		return defaultRoomErr
	}
	if defaultRoomID > 0 {
		fmt.printfln("[Database] Created default room #general (ID %d)", defaultRoomID)
	}
	session, sessionErr := databaseReadSession(conn)
	if len(sessionErr) > 0 {
		defer delete(sessionErr)
		return fmt.aprintf("could not read the database session: %s", sessionErr)
	}
	worker.session = session
	return ""
}

// The connection is gone: says so once, tells the router, and starts to open the next one.
// abandoned (owned) says why when the server gave it up itself.
@(private = "file")
databaseWorkerConnectionLost :: proc(worker: ^DatabaseWorker, abandoned := "") {
	reason := abandoned
	if len(reason) == 0 {
		reason = databaseErrorLine(string(pg.error_message(worker.conn)))
	}
	defer delete(reason)
	fmt.printfln(
		"[Database] Lost the database connection; refusing requests until it is back: %s",
		reason,
	)
	pg.finish(worker.conn)
	worker.conn = nil
	worker.lostAt = time.tick_now()
	IPC_Client_send(worker.ipcEndpoint, DatabaseConnectionChanged{connected = false})
	worker.reopener = databaseReopenerStart(worker)
	if worker.reopener == nil {
		databaseWorkerFail(
			worker,
			strings.clone("could not start the thread that opens the database connection again"),
		)
	}
}

// Takes error over.
@(private = "file")
databaseWorkerFail :: proc(worker: ^DatabaseWorker, error: string) {
	worker.failed = true
	message: Message = DatabaseConnectionFailed {
		error = error,
	}
	if IPC_Client_send(worker.ipcEndpoint, message) != nil {
		fmt.eprintfln("[Database] %s", error)
		IPC__message_deinit(&message)
	}
}

// Runs before every request and on every idle pass: notices a connection that went away, and
// takes the next one over once it is ready. The router hears of the new connection before it
// gets the first answer from it.
databaseWorkerTick :: proc(worker: ^DatabaseWorker) {
	if worker.conn != nil {
		if !databaseConnectionAlive(worker.conn) {
			databaseWorkerConnectionLost(worker)
		}
		return
	}
	if worker.reopener == nil || !sync.atomic_load(&worker.reopener.done) {
		return
	}
	reopener := worker.reopener
	worker.reopener = nil
	defer databaseReopenerStop(reopener)
	if reopener.conn == nil {
		databaseWorkerFail(worker, reopener.failure)
		reopener.failure = ""
		return
	}
	worker.conn = reopener.conn
	worker.session = reopener.session
	reopener.conn = nil
	reopener.session = {}
	fmt.printfln(
		"[Database] Connected to the database again after %v",
		time.duration_round(time.tick_since(worker.lostAt), time.Millisecond),
	)
	IPC_Client_send(worker.ipcEndpoint, DatabaseConnectionChanged{connected = true})
}

// Runs one request, once and within its limits, or refuses it.
databaseWorkerAnswer :: proc(
	worker: ^DatabaseWorker,
	request: common.DatabaseQueryRequest,
) -> common.DatabaseQueryResponse {
	databaseWorkerTick(worker)
	if worker.conn == nil {
		return databaseErrorResponse(strings.clone(DATABASE_UNAVAILABLE_MESSAGE))
	}
	databaseStatementLimits = databaseRequestLimits(
		worker.conn,
		request,
		worker.config.databaseStatementLimit,
	)
	response := databaseExecuteRequest(worker.conn, request)
	limits := databaseStatementLimits
	databaseStatementLimits = {}
	if pg.status(worker.conn) == .Ok {
		return response
	}
	databaseWorkerConnectionLost(
		worker,
		limits.expired ? databaseAbandonedReason(limits, request) : "",
	)
	if response.success {
		return response // it was answered; the connection went after that
	}
	IPC__database_query_response_deinit(response)
	return databaseErrorResponse(strings.clone(DATABASE_ANSWER_LOST_MESSAGE))
}
