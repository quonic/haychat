package server

import "../common"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sys/linux"
import "core:testing"
import "core:thread"
import "core:time"
import "pg"

// The server lock and the worker's connection (#74, #276, database_connection.odin). The tests
// against PostgreSQL share the live proof's database with its running server, which holds the real
// lock, so they fight over keys of their own; the tests that lose a statement, or need another
// schema or another database, make a database of their own beside it.

@(private = "file")
CONNECTION_TEST_LOCK_KEY :: i64(0x4861_7943_6861_74F1)
@(private = "file")
CONNECTION_TEST_WORKER_LOCK_KEY :: i64(0x4861_7943_6861_74F2)

@(test)
testDatabaseServerLockSteps :: proc(t: ^testing.T) {
	_ = t
	limit := 10 * time.Second
	cases := []struct {
		taken:  bool,
		waited: time.Duration,
		step:   DatabaseServerLockStep,
	} {
		{true, 0, .Held},
		{false, 0, .Wait},
		{false, limit - 1, .Wait},
		{false, limit, .GiveUp},
		// The holder went at the last moment: the lock counts, not the clock.
		{true, 2 * limit, .Held},
	}
	for c in cases {
		step := databaseServerLockStep(c.taken, c.waited, limit)
		assert(step == c.step, fmt.tprintf("expected %v, got %v", c, step))
	}
	assert(databaseServerLockStep(false, 0, 0) == .GiveUp, "expected no wait without a limit")
	// Two servers that disagree on it do not see each other.
	assert(
		DATABASE_SERVER_LOCK_KEY == 0x4861794368617402 &&
		DATABASE_SERVER_LOCK_KEY != DATABASE_MIGRATION_LOCK_KEY,
		"expected the lock key pinned and apart from the migration lock's",
	)
	assert(
		DATABASE_STARTUP_ACK_TIMEOUT >
		DATABASE_SERVER_LOCK_START_WAIT + DATABASE_CONNECT_TIMEOUT_SECONDS * time.Second,
		"expected main to wait for the worker's refusal, not to time out first",
	)
}

@(test)
testDatabaseReopenPauseGrowsToItsCap :: proc(t: ^testing.T) {
	_ = t
	want := []time.Duration{0, 500, 1000, 2000, 4000, 8000, 10000, 10000}
	for milliseconds, failures in want {
		pause := databaseReopenPause(failures)
		assert(
			pause == milliseconds * time.Millisecond,
			fmt.tprintf("expected %d ms after %d, got %v", milliseconds, failures, pause),
		)
	}
	assert(databaseReopenPause(1000) == DATABASE_REOPEN_PAUSE_MAX, "expected the pause capped")
}

// Only the same database at this server's schema version is served again.
@(test)
testDatabaseReopenDecisions :: proc(t: ^testing.T) {
	_ = t
	NEWEST :: 24
	same := DatabaseSession {
		database = "16384/1",
	}
	schema := DatabaseMigrationState {
		recordedVersion = NEWEST,
		recordedCount   = NEWEST,
	}
	expect :: proc(
		current: DatabaseSession,
		schema: DatabaseMigrationState,
		want: DatabaseReopenStep,
		wantReason: string,
	) {
		previous := DatabaseSession {
			database = "16384/1",
		}
		step, reason := databaseReopenDecide(previous, current, schema, NEWEST)
		defer delete(reason)
		assert(
			step == want && strings.contains(reason, wantReason),
			fmt.tprintf("expected %v %q, got %v %q", want, wantReason, step, reason),
		)
		assert((step == .Stop) == (len(reason) > 0), "expected a reason exactly for a stop")
	}
	expect(same, schema, .Ready, "")
	expect({database = "16384/1", inRecovery = true}, {}, .Retry, "")
	expect({database = "16385/1"}, schema, .Stop, "another database")
	expect(same, {recordedVersion = 25, recordedCount = 25}, .Stop, "version 25")
	expect(same, {recordedVersion = 23, recordedCount = 23}, .Stop, "version 23")
	expect(same, {recordedVersion = NEWEST, recordedCount = 23}, .Stop, "schema changed")
}

@(test)
testDatabaseErrorLineFoldsWhiteSpace :: proc(t: ^testing.T) {
	_ = t
	line := databaseErrorLine("server closed the connection\n\tunexpectedly \n")
	defer delete(line)
	assert(line == "server closed the connection unexpectedly", line)
}

// What a server that waits for the lock, or gives up on it, says of its holder.
@(test)
testDatabaseServerLockNamesItsHolder :: proc(t: ^testing.T) {
	_ = t
	config := ServerConfig {
		databaseURL  = "db",
		databasePort = 5432,
		databaseUser = "haychat",
		databaseName = "chat",
	}
	expect :: proc(line: string, want: string) {
		defer delete(line)
		assert(line == want, fmt.tprintf("expected %q, got %q", want, line))
	}
	other := DatabaseServerLockHolder {
		session = "PostgreSQL session 7 from 10.0.0.2 since noon",
	}
	expect(
		databaseServerLockWaitLine(other, 10 * time.Second),
		"[Database] Another HayChat server uses this database (PostgreSQL session 7 from " +
		"10.0.0.2 since noon); waiting up to 10s for it to stop",
	)
	expect(
		databaseServerLockRefusal(config, other),
		"another HayChat server is running on the database haychat@db:5432/chat (PostgreSQL " +
		"session 7 from 10.0.0.2 since noon); a database serves one server at a time, so stop " +
		"the other one first",
	)
	own := other
	own.own = true
	expect(
		databaseServerLockWaitLine(own, time.Minute),
		"[Database] The session this server lost still holds the server lock (PostgreSQL " +
		"session 7 from 10.0.0.2 since noon); waiting up to 1m0s for PostgreSQL to end it",
	)
	expect(
		databaseServerLockRefusal(config, own),
		"the session this server lost still holds the server lock on the database " +
		"haychat@db:5432/chat (PostgreSQL session 7 from 10.0.0.2 since noon), and PostgreSQL " +
		"has not ended it",
	)
	unnamed := databaseServerLockRefusal(config, {})
	defer delete(unnamed)
	assert(
		strings.contains(unnamed, "/chat (PostgreSQL did not name its session); "),
		fmt.tprintf("expected no session made up, got %q", unnamed),
	)
}

// A worker the test drives by hand, and the router's queues it reports to.
@(private = "file")
ConnectionTest :: struct {
	h:      RouterTestHarness,
	config: ServerConfig,
	worker: DatabaseWorker,
}

// The limit makes a worker that waits where it must refuse fail its test, which would otherwise
// hang the run. A test that fails or runs out of time never runs its defers, so everything is on
// the heap, where the reopening thread reads config, and goes in a cleanup.
@(private = "file")
connectionTestStart :: proc(
	t: ^testing.T,
	config: ServerConfig,
	limit := 90 * time.Second,
) -> ^ConnectionTest {
	testing.set_fail_timeout(t, limit)
	routerTestLock(t)
	test := new(ConnectionTest)
	test.h = routerTestHarness_init()
	test.config = config
	test.worker = DatabaseWorker_init(&test.config, test.h.databaseFd)
	testing.cleanup(t, proc(data: rawptr) {
			test := (^ConnectionTest)(data)
			DatabaseWorker_deinit(&test.worker)
			routerTestHarness_deinit(&test.h)
			free(test)
		}, test)
	return test
}

// The messages the worker sent main, in order; other messages fail the test.
@(private = "file")
connectionTestMessages :: proc(test: ^ConnectionTest) -> (changes: [dynamic]bool, failure: string) {
	for {
		msg, err := IPC_Client_poll(test.h.pm.config.mainFd)
		if err != nil {
			return changes, failure
		}
		#partial switch m in msg {
		case DatabaseConnectionChanged:
			append(&changes, m.connected)
		case DatabaseConnectionFailed:
			delete(failure)
			failure = m.error
		case:
			assert(false, fmt.tprintf("expected only the connection's messages, got %v", msg))
		}
	}
}

@(private = "file")
connectionTestAsk :: proc(
	test: ^ConnectionTest,
	request: common.DatabaseQueryRequest = common.DatabaseRestrictedUsersRequest{},
) -> (
	success: bool,
	message: string,
) {
	response := databaseWorkerAnswer(&test.worker, request)
	defer IPC__database_query_response_deinit(response)
	return response.success, fmt.tprint(response.message)
}

// Without a connection every request is refused at once, whatever the attempts to open one do,
// and the router hears of the loss once.
@(test)
testDatabaseWorkerRefusesEverythingWithoutAConnection :: proc(t: ^testing.T) {
	// Nothing listens on port 1.
	test := connectionTestStart(
		t,
		{
			databaseURL = "127.0.0.1",
			databasePort = 1,
			databaseUser = "haychat",
			databaseName = "haychat",
		},
		20 * time.Second,
	)
	conninfo := databaseRuntimeConninfo(test.config)
	defer delete(conninfo)
	test.worker.conn = pg.connectdb(conninfo) // a connection in the state a lost one is in
	assert(
		test.worker.conn != nil && pg.status(test.worker.conn) != .Ok,
		"expected no server on port 1",
	)

	start := time.tick_now()
	for _ in 0 ..< 200 {
		success, message := connectionTestAsk(test)
		assert(
			!success && message == DATABASE_UNAVAILABLE_MESSAGE,
			fmt.tprintf("expected every request refused, got %v %q", success, message),
		)
	}
	assert(time.tick_since(start) < 5 * time.Second, "expected the refusals not to wait")
	changes, failure := connectionTestMessages(test)
	defer delete(changes)
	assert(
		len(changes) == 1 && !changes[0] && failure == "",
		fmt.tprintf("expected the loss reported once, got %v %q", changes, failure),
	)
}

// Stands in for PostgreSQL: lets one client in, reads its first statement and closes the
// connection instead of answering. Nobody gets in after that.
@(private = "file")
ConnectionTestSilentServer :: struct {
	listener: net.TCP_Socket,
	thread:   ^thread.Thread,
	served:   bool, // a statement was read; the thread's until it has ended
}

@(private = "file")
connectionTestSilentServerRun :: proc(server: ^ConnectionTestSilentServer) {
	client, _, acceptErr := net.accept_tcp(server.listener)
	net.close(server.listener)
	if acceptErr != nil {
		return
	}
	defer net.close(client)
	buffer: [4096]byte
	for {
		// Each of these is one message, and the client waits for the answer to it.
		size, err := net.recv_tcp(client, buffer[:])
		if err != nil || size < 8 {
			return
		}
		code := u32(buffer[4]) << 24 | u32(buffer[5]) << 16 | u32(buffer[6]) << 8 | u32(buffer[7])
		switch code {
		case 80877103, 80877104: // SSLRequest, GSSENCRequest: no
			net.send_tcp(client, {'N'})
		case 3 << 16: // StartupMessage: AuthenticationOk, ReadyForQuery (idle)
			net.send_tcp(client, {'R', 0, 0, 0, 8, 0, 0, 0, 0, 'Z', 0, 0, 0, 5, 'I'})
		case:
			server.served = true
			return
		}
	}
}

// The request that was running when the connection went may have worked, and its answer says so;
// the ones after it never reached the database, and theirs says that.
@(test)
testDatabaseWorkerTellsALostAnswerFromARefusal :: proc(t: ^testing.T) {
	assert(
		strings.contains(DATABASE_ANSWER_LOST_MESSAGE, "before it knew whether this worked") &&
		strings.contains(DATABASE_UNAVAILABLE_MESSAGE, "cannot reach its database"),
		"expected each sentence to say what is known",
	)
	listener, listenErr := net.listen_tcp({net.IP4_Loopback, 0})
	assert(listenErr == nil, fmt.tprintf("expected a loopback listener, got %v", listenErr))
	endpoint, endpointErr := net.bound_endpoint(listener)
	assert(endpointErr == nil, "expected the listener's port")
	server := new(ConnectionTestSilentServer)
	server.listener = listener
	server.thread = thread.create_and_start_with_poly_data(server, connectionTestSilentServerRun)
	assert(server.thread != nil, "expected the stand-in's thread")
	// Runs after the worker's cleanup, which has closed the connection the thread may be reading.
	testing.cleanup(t, proc(data: rawptr) {
			server := (^ConnectionTestSilentServer)(data)
			thread.join(server.thread)
			thread.destroy(server.thread)
			free(server)
		}, server)
	test := connectionTestStart(
		t,
		{
			databaseURL = "127.0.0.1",
			databasePort = endpoint.port,
			databaseUser = "haychat",
			databaseName = "haychat",
		},
		20 * time.Second,
	)
	conn, openErr := databaseOpenRuntimeConnection(test.config)
	assert(len(openErr) == 0, openErr)
	test.worker.conn = conn

	success, message := connectionTestAsk(test)
	assert(
		!success && message == DATABASE_ANSWER_LOST_MESSAGE,
		fmt.tprintf("expected the lost answer named, got %v %q", success, message),
	)
	for _ in 0 ..< 3 {
		success, message = connectionTestAsk(test)
		assert(
			!success && message == DATABASE_UNAVAILABLE_MESSAGE,
			fmt.tprintf("expected later requests refused, got %v %q", success, message),
		)
	}
	thread.join(server.thread)
	assert(server.served, "expected the first request sent")
}

// Two sessions fight over the lock: the second is refused with the holder named, and gets it as
// soon as the first has ended, however that came.
@(test)
testDatabaseServerLockIsHeldByOneSessionAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	stop := false
	take :: proc(
		conn: pg.Conn,
		limit: time.Duration,
		stop: ^bool,
	) -> (
		DatabaseServerLockOutcome,
		string,
	) {
		outcome, holder, detail := databaseTakeServerLock(
			conn,
			CONNECTION_TEST_LOCK_KEY,
			limit,
			stop,
		)
		defer delete(holder.session)
		defer delete(detail)
		assert(!holder.own, "expected no session taken for one the server lost")
		return outcome, len(detail) > 0 ? fmt.tprint(detail) : fmt.tprint(holder.session)
	}
	first, second := databaseSQLTestOpen(t), databaseSQLTestOpen(t)
	outcome, detail := take(first, 0, &stop)
	assert(outcome == .Held, fmt.tprintf("expected a free lock, got %v %q", outcome, detail))
	outcome, detail = take(second, 600 * time.Millisecond, &stop)
	assert(
		outcome == .Refused &&
		strings.contains(detail, fmt.tprintf("session %d from ", pg.backend_pid(first))),
		fmt.tprintf("expected the holder named, got %v %q", outcome, detail),
	)
	// A shutdown does not wait for the lock.
	stop = true
	outcome, _ = take(second, time.Minute, &stop)
	assert(outcome == .Stopped, fmt.tprintf("expected the wait to end, got %v", outcome))
	stop = false

	// Only the session with this process ID and this start is ended.
	session, sessionErr := databaseReadSession(first)
	assert(len(sessionErr) == 0, sessionErr)
	defer DatabaseSession_deinit(&session)
	assert(
		session.backendPID == int(pg.backend_pid(first)) &&
		len(session.database) > 0 &&
		!session.inRecovery,
		fmt.tprintf("expected the session described, got %v", session),
	)
	reused := DatabaseSession {
		backendPID   = session.backendPID,
		backendStart = "2001-01-01 00:00:00+00",
	}
	databaseEndSession(second, reused)
	outcome, _ = take(second, 600 * time.Millisecond, &stop)
	assert(outcome == .Refused, "expected a session that started at another time left alone")
	// A server that lost the first session tells it from another server's.
	keyParam := fmt.ctprintf("%d", CONNECTION_TEST_LOCK_KEY)
	for lost in ([]DatabaseSession{session, reused, {}}) {
		holder := databaseServerLockHolder(second, keyParam, lost)
		defer delete(holder.session)
		assert(
			holder.own == (lost == session) && len(holder.session) > 0,
			fmt.tprintf("expected the holder told apart from %v, got %v", lost, holder),
		)
	}
	databaseEndSession(second, session)
	outcome, detail = take(second, 20 * time.Second, &stop)
	assert(outcome == .Held, fmt.tprintf("expected the lock given back, got %v %q", outcome, detail))
	nobody := databaseServerLockHolder(first, keyParam, {})
	assert(nobody == {}, "expected nobody named by a session that has ended")
	// PostgreSQL gives the lock back a moment before it closes the session's socket.
	alive := true
	for start := time.tick_now(); alive && time.tick_since(start) < 20 * time.Second; {
		alive = databaseConnectionAlive(first)
		time.sleep(5 * time.Millisecond)
	}
	assert(!alive, "expected the ended session noticed without a query")
	assert(databaseConnectionAlive(second), "expected the other session untouched")
}

// The worker's connection is ended under it: requests are refused, the next connection holds the
// lock before anything runs on it, and work goes on. Then another session waits for the lock when
// the connection goes, as a second server would: the worker gives up and says that the server
// must stop.
@(test)
testDatabaseWorkerOpensItsConnectionAgainAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	other := databaseSQLTestOpen(t)
	thief := databaseSQLTestOpen(t)
	test := connectionTestStart(t, databaseSQLTestConfig())
	worker := &test.worker
	worker.lockKey = CONNECTION_TEST_WORKER_LOCK_KEY
	worker.lockWait = time.Second
	stop := false
	startErr := databaseWorkerStart(worker, &stop)
	assert(len(startErr) == 0, startErr)
	refused :: proc(conn: pg.Conn, key: i64, stop: ^bool) -> bool {
		outcome, holder, detail := databaseTakeServerLock(conn, key, 0, stop)
		delete(holder.session)
		delete(detail)
		return outcome == .Refused
	}
	assert(
		refused(other, worker.lockKey, &stop),
		"expected the worker to hold the lock from its start",
	)

	end :: proc(conn: pg.Conn, pid: int) {
		databaseDefaultRoomTestExec(
			conn,
			"end the worker's session",
			fmt.tprintf("SELECT pg_terminate_backend(%d)", pid),
		)
	}
	firstPID := worker.session.backendPID
	success, message := connectionTestAsk(test)
	assert(success, message)
	end(other, firstPID)
	deadline := time.tick_add(time.tick_now(), 30 * time.Second)
	sawRefusal := false
	for {
		success, message = connectionTestAsk(test)
		if !success {
			sawRefusal = true
			assert(
				message == DATABASE_UNAVAILABLE_MESSAGE || message == DATABASE_ANSWER_LOST_MESSAGE,
				fmt.tprintf("expected the outage named, got %q", message),
			)
		} else if sawRefusal {
			break
		}
		assert(time.tick_diff(time.tick_now(), deadline) > 0, "expected the connection back")
		time.sleep(20 * time.Millisecond)
	}
	assert(
		worker.session.backendPID != firstPID &&
		worker.session.backendPID == int(pg.backend_pid(worker.conn)),
		"expected a new session",
	)
	assert(refused(other, worker.lockKey, &stop), "expected the new session to hold the lock")
	changes, failure := connectionTestMessages(test)
	assert(
		len(changes) == 2 && !changes[0] && changes[1] && failure == "",
		fmt.tprintf("expected the loss and the return reported, got %v %q", changes, failure),
	)
	delete(changes)

	// PostgreSQL hands the lock to whoever already waits for it. Asked without waiting for the
	// answer, which only comes once the worker's session is gone.
	query := fmt.ctprintf("SELECT pg_advisory_lock(%d)", worker.lockKey)
	assert(bool(pg.send_query(thief, query)), "expected the lock asked for")
	waiting := fmt.ctprintf(
		"SELECT 1 FROM pg_locks WHERE pid = %d AND locktype = 'advisory' AND NOT granted",
		pg.backend_pid(thief),
	)
	for {
		result := pg.exec(other, waiting)
		found := pg.n_tuples(result) == 1
		pg.clear(result)
		if found {
			break
		}
		assert(time.tick_diff(time.tick_now(), deadline) > 0, "expected the thief to wait")
		time.sleep(20 * time.Millisecond)
	}
	end(other, worker.session.backendPID)
	deadline = time.tick_add(time.tick_now(), 30 * time.Second)
	for !worker.failed {
		databaseWorkerTick(worker)
		assert(time.tick_diff(time.tick_now(), deadline) > 0, "expected the worker to give up")
		time.sleep(20 * time.Millisecond)
	}
	success, message = connectionTestAsk(test)
	assert(!success && message == DATABASE_UNAVAILABLE_MESSAGE, "expected requests refused still")
	changes, failure = connectionTestMessages(test)
	defer delete(changes)
	defer delete(failure)
	assert(
		len(changes) == 1 &&
		strings.contains(failure, "another HayChat server is running") &&
		strings.contains(failure, fmt.tprintf("session %d from ", pg.backend_pid(thief))),
		fmt.tprintf("expected the server told to stop and why, got %v %q", changes, failure),
	)
}

// A database of the test's own, with a worker on it that holds the real server lock there.
@(private = "file")
ConnectionTestDatabase :: struct {
	test:    ^ConnectionTest,
	control: pg.Conn, // to the SQL test's database, so it stands while this one is closed
	witness: pg.Conn, // to this one
	name:    string, // owned
}

@(private = "file")
connectionTestDatabaseStart :: proc(t: ^testing.T) -> ^ConnectionTestDatabase {
	control := databaseSQLTestOpen(t)
	database := new(ConnectionTestDatabase)
	database.control = control
	database.name = fmt.aprintf(
		"haychat_connection_test_%d",
		time.time_to_unix_nano(time.now()),
	)
	// Cleanups run last to first: the worker's, this one, then control's.
	testing.cleanup(t, proc(data: rawptr) {
			database := (^ConnectionTestDatabase)(data)
			pg.finish(database.witness)
			for suffix in ([]string{"", "_old"}) {
				// Not the temp allocator: that belongs to the test's thread.
				query := fmt.aprintf(
					"DROP DATABASE IF EXISTS %s%s WITH (FORCE)",
					database.name,
					suffix,
				)
				err := databaseMigrationExec(database.control, "drop the test's database", query)
				if len(err) > 0 {
					fmt.eprintfln("[SQL test cleanup] %s", err)
				}
				delete(err)
				delete(query)
			}
			delete(database.name)
			free(database)
		}, database)
	databaseDefaultRoomTestExec(
		control,
		"create the test's database",
		fmt.tprintf("CREATE DATABASE %s", database.name),
	)
	config := databaseSQLTestConfig()
	config.databaseName = database.name
	database.test = connectionTestStart(t, config)
	stop := false
	startErr := databaseWorkerStart(&database.test.worker, &stop)
	assert(len(startErr) == 0, startErr)
	witness, openErr := databaseOpenRuntimeConnection(config)
	assert(len(openErr) == 0, openErr)
	database.witness = witness
	return database
}

// Whether PostgreSQL lets new sessions into the database; the ones it has stay.
@(private = "file")
connectionTestDatabaseAllow :: proc(database: ^ConnectionTestDatabase, allow: bool) {
	databaseDefaultRoomTestExec(
		database.control,
		"open or close the test's database",
		fmt.tprintf("ALTER DATABASE %s WITH ALLOW_CONNECTIONS %v", database.name, allow),
	)
}

@(private = "file")
connectionTestCount :: proc(conn: pg.Conn, query: cstring) -> int {
	value := databaseDefaultRoomTestValue(conn, query)
	defer delete(value)
	count, ok := strconv.parse_int(value)
	assert(ok, fmt.tprintf("expected a number from %q, got %q", query, value))
	return count
}

// Drives the worker, as its loop does when nobody asks for anything, until it has a connection
// again or has given up.
@(private = "file")
connectionTestAwaitWorker :: proc(worker: ^DatabaseWorker) {
	for deadline := time.tick_add(time.tick_now(), 30 * time.Second);
	    worker.conn == nil && !worker.failed; {
		assert(
			time.tick_diff(time.tick_now(), deadline) > 0,
			"expected the connection back, or the worker to give up",
		)
		time.sleep(10 * time.Millisecond)
		databaseWorkerTick(worker)
	}
}

// Every insert into rooms counts itself in a sequence, which no rollback undoes, and then waits
// for the gate, an advisory lock the test holds.
@(private = "file")
CONNECTION_TEST_GATE_SQL ::
	"CREATE SEQUENCE connection_test_runs; " +
	"CREATE FUNCTION connection_test_gate() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN " +
	"PERFORM nextval('connection_test_runs'); PERFORM pg_advisory_xact_lock_shared(4711); " +
	"RETURN NEW; END $$; " +
	"CREATE TRIGGER connection_test_gate BEFORE INSERT ON rooms FOR EACH ROW " +
	"EXECUTE FUNCTION connection_test_gate()"
@(private = "file")
CONNECTION_TEST_RUNS_SQL ::
	"SELECT CASE WHEN is_called THEN last_value ELSE 0 END FROM connection_test_runs"

// Cuts the worker's connection, as a network would, once run number run of the insert waits at
// the gate. PostgreSQL does not hear of it before it answers. It uses the test's own connections,
// which the test leaves alone until it has joined the thread.
@(private = "file")
ConnectionTestCut :: struct {
	database: ^ConnectionTestDatabase,
	run:      int,
	close:    bool, // let no new session in first
}

@(private = "file")
connectionTestCutRun :: proc(cut: ^ConnectionTestCut) {
	// Without an assertion: a failure on this thread would end the whole run. The test finds an
	// answer it did not expect.
	for start := time.tick_now(); time.tick_since(start) < 30 * time.Second; {
		result := pg.exec(cut.database.witness, CONNECTION_TEST_RUNS_SQL)
		runs := databaseGetIntOrZero(result, 0, 0)
		pg.clear(result)
		if runs >= cut.run {
			break
		}
		time.sleep(5 * time.Millisecond)
	}
	if cut.close {
		query := fmt.caprintf(
			"ALTER DATABASE %s WITH ALLOW_CONNECTIONS false",
			cut.database.name,
		)
		defer delete(query)
		pg.clear(pg.exec(cut.database.control, query))
	}
	linux.shutdown(linux.Fd(pg.socket(cut.database.test.worker.conn)), .RDWR)
}

// The promise of #276: a statement whose answer was lost is reported as unknown, whether it was
// committed or not, and is never run a second time.
@(test)
testDatabaseWorkerNeverRunsALostStatementAgainAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	database := connectionTestDatabaseStart(t)
	worker := &database.test.worker
	// Longer than PostgreSQL takes to end a session, which the second half waits for.
	worker.lockWait = 15 * time.Second
	witness := database.witness
	userID := databaseSQLTestCreateUser(witness, "connection-test")
	databaseDefaultRoomTestExec(
		witness,
		"make the account an admin",
		fmt.tprintf(
			"INSERT INTO user_server_roles (user_id, role_id) " +
			"SELECT %d, id FROM server_roles WHERE name = 'admin'",
			userID,
		),
	)
	databaseDefaultRoomTestExec(witness, "make the gate", CONNECTION_TEST_GATE_SQL)

	// lose asks for a room whose insert waits at the gate, and cuts the connection there.
	lose :: proc(
		database: ^ConnectionTestDatabase,
		userID: int,
		name: string,
		cut: ConnectionTestCut,
	) {
		cut := cut
		cutter := thread.create_and_start_with_poly_data(&cut, connectionTestCutRun)
		success, message := connectionTestAsk(
			database.test,
			common.DatabaseCreateRoomRequest {
				creatorUserId = userID,
				name = name,
				roomType = .Chat,
				access = .AdminInvite,
				historyVisibility = .Full,
				creatorJoins = true,
			},
		)
		thread.join(cutter)
		thread.destroy(cutter)
		assert(
			!success && message == DATABASE_ANSWER_LOST_MESSAGE,
			fmt.tprintf("expected the outcome of %q unknown, got %v %q", name, success, message),
		)
	}
	gate :: proc(witness: pg.Conn, function: string) {
		databaseDefaultRoomTestExec(
			witness,
			"open or close the gate",
			fmt.tprintf("SELECT %s(4711)", function),
		)
	}
	// Later requests are answered, and nothing is run for the lost one.
	expectOnce :: proc(database: ^ConnectionTestDatabase, name: string, rooms, runs: int) {
		connectionTestAwaitWorker(&database.test.worker)
		for _ in 0 ..< 3 {
			success, message := connectionTestAsk(database.test)
			assert(success, fmt.tprintf("expected the connection back after %q: %s", name, message))
		}
		query := fmt.ctprintf("SELECT count(*) FROM rooms WHERE name = '%s'", name)
		stored := connectionTestCount(database.witness, query)
		ran := connectionTestCount(database.witness, CONNECTION_TEST_RUNS_SQL)
		assert(
			stored == rooms && ran == runs,
			fmt.tprintf(
				"expected %d rooms %q after run %d, got %d after run %d",
				rooms,
				name,
				runs,
				stored,
				ran,
			),
		)
	}

	// Committed: PostgreSQL finishes the statement after the connection went.
	gate(witness, "pg_advisory_lock")
	lose(database, userID, "committed", {database = database, run = 1, close = true})
	committed: cstring = "SELECT count(*) FROM rooms WHERE name = 'committed'"
	assert(connectionTestCount(witness, committed) == 0, "expected the insert at the gate still")
	success, message := connectionTestAsk(database.test)
	assert(
		!success && message == DATABASE_UNAVAILABLE_MESSAGE,
		fmt.tprintf("expected the next request refused, got %v %q", success, message),
	)
	gate(witness, "pg_advisory_unlock")
	for deadline := time.tick_add(time.tick_now(), 30 * time.Second);
	    connectionTestCount(witness, committed) == 0; {
		assert(time.tick_diff(time.tick_now(), deadline) > 0, "expected the insert committed")
		time.sleep(10 * time.Millisecond)
	}
	connectionTestDatabaseAllow(database, true)
	expectOnce(database, "committed", 1, 1)

	// Not committed: the statement still waits at the gate when the server is back, in a session
	// that holds the server lock. The server ends its own session, and the insert with it.
	gate(witness, "pg_advisory_lock")
	lose(database, userID, "ended", {database = database, run = 2})
	expectOnce(database, "ended", 0, 2)
	gate(witness, "pg_advisory_unlock")
	expectOnce(database, "ended", 0, 2)

	changes, failure := connectionTestMessages(database.test)
	defer delete(changes)
	assert(
		len(changes) == 4 && !changes[0] && changes[1] && !changes[2] && changes[3],
		fmt.tprintf("expected two losses and two returns, got %v %q", changes, failure),
	)
}

// Ends the worker's session and expects it to give up for a reason that contains why.
@(private = "file")
connectionTestExpectGivesUp :: proc(database: ^ConnectionTestDatabase, why: string) {
	worker := &database.test.worker
	connectionTestAwaitWorker(worker)
	changes, failure := connectionTestMessages(database.test)
	defer delete(changes)
	defer delete(failure)
	assert(
		worker.failed && worker.conn == nil && strings.contains(failure, why),
		fmt.tprintf("expected the server told to stop (%q), got %v %q", why, changes, failure),
	)
	success, message := connectionTestAsk(database.test)
	assert(
		!success && message == DATABASE_UNAVAILABLE_MESSAGE,
		fmt.tprintf("expected requests refused still, got %v %q", success, message),
	)
}

@(private = "file")
connectionTestEndSessions :: proc(database: ^ConnectionTestDatabase) {
	databaseDefaultRoomTestExec(
		database.control,
		"end the sessions in the test's database",
		fmt.tprintf(
			"SELECT pg_terminate_backend(pid, 20000) FROM pg_stat_activity WHERE datname = '%s'",
			database.name,
		),
	)
	databaseWorkerTick(&database.test.worker)
	assert(database.test.worker.conn == nil, "expected the loss noticed")
}

// Another server migrated the database while this one had no connection.
@(test)
testDatabaseWorkerGivesUpOnAChangedSchemaAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	database := connectionTestDatabaseStart(t)
	databaseDefaultRoomTestExec(
		database.witness,
		"record a newer migration",
		fmt.tprintf(
			"INSERT INTO schema_migrations (version, name) VALUES (%d, 'newer')",
			len(DATABASE_MIGRATIONS) + 1,
		),
	)
	connectionTestEndSessions(database)
	connectionTestExpectGivesUp(database, "the database schema changed")
}

// Another database has the old one's name when the server is back, as after a restore.
@(test)
testDatabaseWorkerGivesUpOnAnotherDatabaseAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	database := connectionTestDatabaseStart(t)
	connectionTestDatabaseAllow(database, false)
	connectionTestEndSessions(database)
	for query in ([]string {
			"ALTER DATABASE %s RENAME TO %s_old",
			// The old one's tables and version, so only its identity tells them apart.
			"CREATE DATABASE %s TEMPLATE %s_old",
		}) {
		databaseDefaultRoomTestExec(
			database.control,
			"replace the test's database",
			fmt.tprintf(query, database.name, database.name),
		)
	}
	connectionTestExpectGivesUp(database, "another database answers at the same address")
}
