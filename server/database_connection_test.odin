package server

import "../common"
import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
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
	// The last line is libpq's answer to being asked for more after that.
	for rest in ([]string{" \n", "\ninvalid socket\n"}) {
		text := fmt.tprintf("server closed the connection\n\tunexpectedly%s", rest)
		line := databaseErrorLine(text)
		defer delete(line)
		assert(line == "server closed the connection unexpectedly", line)
	}
	alone := databaseErrorLine("invalid socket\n")
	defer delete(alone)
	assert(alone == "invalid socket", alone)
}

// The classes are PostgreSQL's (its appendix "Error Codes"), and only three pass by themselves.
@(test)
testDatabaseErrorsThatPassByThemselves :: proc(t: ^testing.T) {
	passing := []string{"40001", "40P01", "53100", "53200", "53300", "57014", "57P01", "57P03"}
	for state in passing {
		assert(databaseErrorIsPassing(state), fmt.tprintf("expected %s to pass by itself", state))
	}
	// A missing right or table, a refused row, a damaged one, PostgreSQL's own bug, and an answer
	// without a SQLSTATE, which is libpq's.
	lasting := []string{"42501", "42P01", "23505", "XX001", "XX000", "P0001", "00000", "", "53"}
	for state in lasting {
		assert(!databaseErrorIsPassing(state), fmt.tprintf("expected %s to last", state))
	}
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
		"[Database] Another HayChat server uses this database, or PostgreSQL has not ended the " +
		"session of one that stopped (PostgreSQL session 7 from 10.0.0.2 since noon); waiting " +
		"up to 10s",
	)
	expect(
		databaseServerLockRefusal(config, other),
		"another HayChat server is running on the database haychat@db:5432/chat, or PostgreSQL " +
		"has not ended the session of one that stopped (PostgreSQL session 7 from 10.0.0.2 since " +
		"noon); a database serves one server at a time, so stop the other one first, or restart " +
		"PostgreSQL if there is none",
	)
	own := other
	own.own = true
	expect(
		databaseServerLockWaitLine(own, time.Minute),
		"[Database] The session this server lost still holds the server lock (PostgreSQL " +
		"session 7 from 10.0.0.2 since noon); waiting for PostgreSQL to end it. If it does not, " +
		"restart PostgreSQL",
	)
	unnamed := databaseServerLockRefusal(config, {})
	defer delete(unnamed)
	assert(
		strings.contains(unnamed, "(PostgreSQL did not name it); "),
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
	test.worker = DatabaseWorker_init(&test.config, test.h.databaseEndpoint)
	testing.cleanup(t, proc(data: rawptr) {
			test := (^ConnectionTest)(data)
			DatabaseWorker_deinit(&test.worker)
			routerTestHarness_deinit(&test.h)
			free(test)
		}, test)
	return test
}

// The messages about the connection the worker sent main, in order. Those of its start are passed
// over, and others fail the test.
@(private = "file")
connectionTestMessages :: proc(test: ^ConnectionTest) -> (changes: [dynamic]bool, failure: string) {
	for {
		msg, err := IPC_Client_poll(test.h.pm.config.mainEndpoint)
		if err != nil {
			return changes, failure
		}
		#partial switch m in msg {
		case DatabaseConnectionChanged:
			append(&changes, m.connected)
		case DatabaseConnectionFailed:
			delete(failure)
			failure = m.error
		case DatabaseMigrationStarted, DatabaseMigrationsCommitted:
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

// What the stand-in does with the first statement.
@(private = "file")
ConnectionTestStandInMode :: enum {
	Closes, // reads it and closes the connection instead of answering
	Interrupts, // answers the first two of them, and closes the connection before it is done
	Freezes, // reads it and says nothing, while its host answers TCP still
	Deaf, // does not even read it
	Refuses, // refuses it for lack of memory (53200), and what comes after it for a right (42501)
}

// Stands in for PostgreSQL: lets one client in and then does what its mode says. Nobody gets in
// after that. It hangs up in the end, so what waits for it without a limit fails its test and does
// not hang the run.
@(private = "file")
CONNECTION_TEST_STAND_IN_PATIENCE :: 15 * time.Second

@(private = "file")
ConnectionTestStandIn :: struct {
	listener: net.TCP_Socket,
	thread:   ^thread.Thread,
	mode:     ConnectionTestStandInMode,
	served:   bool, // a statement was read; the thread's until it has ended
	stop:     bool, // ends a deaf one
}

@(private = "file")
connectionTestStandInRun :: proc(server: ^ConnectionTestStandIn) {
	client, _, acceptErr := net.accept_tcp(server.listener)
	net.close(server.listener)
	if acceptErr != nil {
		return
	}
	defer net.close(client)
	net.set_option(client, .Receive_Timeout, CONNECTION_TEST_STAND_IN_PATIENCE)
	refusal := "53200"
	buffer: [4096]byte
	for {
		// Each of these is one message, and the client waits for the answer to it.
		size, err := net.recv_tcp(client, buffer[:])
		if err != nil || size < 8 {
			return
		}
		if server.served {
			continue // frozen: until the client hangs up
		}
		code := u32(buffer[4]) << 24 | u32(buffer[5]) << 16 | u32(buffer[6]) << 8 | u32(buffer[7])
		switch code {
		case 80877103, 80877104: // SSLRequest, GSSENCRequest: no
			net.send_tcp(client, {'N'})
		case 3 << 16: // StartupMessage: AuthenticationOk, ReadyForQuery (idle)
			net.send_tcp(client, {'R', 0, 0, 0, 8, 0, 0, 0, 0, 'Z', 0, 0, 0, 5, 'I'})
			for start := time.tick_now();
			    server.mode == .Deaf &&
			    !sync.atomic_load(&server.stop) &&
			    time.tick_since(start) < CONNECTION_TEST_STAND_IN_PATIENCE; {
				time.sleep(5 * time.Millisecond)
			}
			if server.mode == .Deaf {
				return
			}
		case:
			if server.mode == .Refuses {
				answer: [64]byte // ErrorResponse, ReadyForQuery (idle)
				fields := fmt.bprintf(answer[5:], "SERROR\x00C%s\x00Mrefused\x00\x00", refusal)
				answer[0], answer[4] = 'E', byte(4 + len(fields))
				end := 5 + len(fields)
				copy(answer[end:], []byte{'Z', 0, 0, 0, 5, 'I'})
				net.send_tcp(client, answer[:end + 6])
				refusal = "42501"
				continue
			}
			sync.atomic_store(&server.served, true)
			if server.mode == .Interrupts {
				done := [?]byte{'C', 0, 0, 0, 8, 'S', 'E', 'T', 0} // CommandComplete
				net.send_tcp(client, done[:])
				net.send_tcp(client, done[:])
			}
			if server.mode == .Closes || server.mode == .Interrupts {
				return
			}
		}
	}
}

// Starts a stand-in, and names it as a server's database. Start it before what connects to it:
// its cleanup joins the thread, which ends with the connection.
@(private = "file")
connectionTestStandInStart :: proc(
	t: ^testing.T,
	mode: ConnectionTestStandInMode,
) -> (
	server: ^ConnectionTestStandIn,
	config: ServerConfig,
) {
	listener, listenErr := net.listen_tcp({net.IP4_Loopback, 0})
	assert(listenErr == nil, fmt.tprintf("expected a loopback listener, got %v", listenErr))
	endpoint, endpointErr := net.bound_endpoint(listener)
	assert(endpointErr == nil, "expected the listener's port")
	server = new(ConnectionTestStandIn)
	server.listener = listener
	server.mode = mode
	server.thread = thread.create_and_start_with_poly_data(server, connectionTestStandInRun)
	assert(server.thread != nil, "expected the stand-in's thread")
	testing.cleanup(t, proc(data: rawptr) {
			server := (^ConnectionTestStandIn)(data)
			sync.atomic_store(&server.stop, true)
			thread.join(server.thread)
			thread.destroy(server.thread)
			free(server)
		}, server)
	return server, {
		databaseURL = "127.0.0.1",
		databasePort = endpoint.port,
		databaseUser = "haychat",
		databaseName = "haychat",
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
	server, config := connectionTestStandInStart(t, .Closes)
	test := connectionTestStart(t, config, 20 * time.Second)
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

// #291: PostgreSQL is frozen, and its host still answers TCP. The request under way is given up
// after its limit with the answer of a lost connection, the ones behind it are refused at once,
// and the router hears of the loss once.
@(test)
testDatabaseWorkerGivesAFrozenDatabaseUp :: proc(t: ^testing.T) {
	server, config := connectionTestStandInStart(t, .Freezes)
	config.databaseStatementLimit = 400 * time.Millisecond
	test := connectionTestStart(t, config, 30 * time.Second)
	conn, openErr := databaseOpenRuntimeConnection(test.config)
	assert(len(openErr) == 0, openErr)
	test.worker.conn = conn

	start := time.tick_now()
	success, message := connectionTestAsk(test)
	took := time.tick_since(start)
	assert(
		!success && message == DATABASE_ANSWER_LOST_MESSAGE,
		fmt.tprintf("expected the outcome unknown, got %v %q", success, message),
	)
	assert(
		took >= config.databaseStatementLimit && took < 10 * time.Second,
		fmt.tprintf("expected the request given up at its limit, got %v", took),
	)
	start = time.tick_now()
	for _ in 0 ..< 200 {
		success, message = connectionTestAsk(test)
		assert(
			!success && message == DATABASE_UNAVAILABLE_MESSAGE,
			fmt.tprintf("expected later requests refused, got %v %q", success, message),
		)
	}
	assert(time.tick_since(start) < 5 * time.Second, "expected the refusals not to wait")
	thread.join(server.thread)
	assert(server.served, "expected the first request sent")
	changes, failure := connectionTestMessages(test)
	defer delete(changes)
	assert(
		len(changes) == 1 && !changes[0] && failure == "",
		fmt.tprintf("expected the loss reported once, got %v %q", changes, failure),
	)
}

// Nor may sending wait: a statement larger than what the sockets hold, to a PostgreSQL that reads
// nothing, ends at its limit too, and closing the connection does not wait for the rest to go.
@(test)
testDatabaseStatementIsGivenUpWhileItIsSent :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 30 * time.Second)
	_, config := connectionTestStandInStart(t, .Deaf)
	conn, openErr := databaseOpenRuntimeConnection(config)
	assert(len(openErr) == 0, openErr)
	parameter := make([]u8, 32 * 1024 * 1024 + 1)
	defer delete(parameter)
	for &character in parameter[:len(parameter) - 1] {
		character = 'x'
	}
	params := [1][^]byte{raw_data(parameter)}
	databaseStatementLimits = {
		conn      = conn,
		statement = 300 * time.Millisecond,
	}
	start := time.tick_now()
	result := databaseExecParams(conn, "SELECT length($1)", params[:])
	expired := databaseStatementLimits.expired
	databaseStatementLimits = {}
	failed := result == nil || pg.result_status(result) == .Fatal_Error
	pg.clear(result)
	assert(
		failed && expired && pg.status(conn) == .Bad,
		"expected the statement given up and the connection with it",
	)
	pg.finish(conn)
	took := time.tick_since(start)
	assert(
		took >= 300 * time.Millisecond && took < 10 * time.Second,
		fmt.tprintf("expected it to end at its limit, got %v", took),
	)
}

// Results that arrived before the connection went do not hide that the last one did not: whoever
// asked would take the statements for done.
@(test)
testDatabaseExecCountsTheLastResult :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 30 * time.Second)
	_, config := connectionTestStandInStart(t, .Interrupts)
	conn, openErr := databaseOpenRuntimeConnection(config)
	assert(len(openErr) == 0, openErr)
	defer pg.finish(conn)
	start := time.tick_now()
	assert(bool(pg.send_query(conn, "SET a = 1; SET b = 1; SET c = 1")), "expected it sent")
	// Until both answers and the end are here, which is when the connection counts as gone.
	for pg.status(conn) == .Ok {
		pg.consume_input(conn)
		time.sleep(time.Millisecond)
	}
	result := databaseAwaitResult(conn, start)
	defer pg.clear(result)
	assert(
		pg.result_status(result) == .Fatal_Error,
		fmt.tprintf("expected no success, got %v", pg.result_status(result)),
	)
}

// What a request failed of is what PostgreSQL said first: the statements after that one may be
// refused only because it was (25P02), or for something else.
@(test)
testDatabaseKeepsTheFirstRefusal :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 30 * time.Second)
	_, config := connectionTestStandInStart(t, .Refuses)
	conn, openErr := databaseOpenRuntimeConnection(config)
	assert(len(openErr) == 0, openErr)
	defer pg.finish(conn)
	databaseRefusedSQLState = {}
	for sqlState in ([]string{"53200", "42501"}) {
		result := databaseExec(conn, "SELECT 1")
		defer pg.clear(result)
		got := string(pg.result_error_field(result, .SQL_State))
		assert(got == sqlState, fmt.tprintf("expected a refusal with %s, got %q", sqlState, got))
		first := string(databaseRefusedSQLState[:])
		assert(first == "53200", fmt.tprintf("expected the first kept, got %q", first))
	}
}

// A sign-in that brings lists of devices begins a transaction, and PostgreSQL may refuse even
// that for a reason that passes (#328).
@(test)
testSignInWhoseTransactionIsRefusedMayPass :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 30 * time.Second)
	_, config := connectionTestStandInStart(t, .Refuses)
	conn, openErr := databaseOpenRuntimeConnection(config)
	assert(len(openErr) == 0, openErr)
	defer pg.finish(conn)
	list := [?]u8{1}
	lists := make([dynamic][]u8, context.temp_allocator)
	append(&lists, list[:])
	for passing in ([]bool{true, false}) {
		response := databaseExecuteRequest(
			conn,
			common.DatabaseUserIdentityRequest{nickname = "alice", deviceLists = lists},
		)
		defer IPC__database_query_response_deinit(response)
		assert(
			!response.success &&
			response.passing == passing &&
			response.message == DATABASE_STATEMENT_FAILED_MESSAGE,
			fmt.tprintf("expected a refusal with passing %v, got %v", passing, response),
		)
	}
}

// PostgreSQL lets the worker's next connection in and freezes at the first statement on it. The
// statement is given up after limit, if there is one; whoever stops the server waits for neither.
@(private = "file")
connectionTestFreezeReopener :: proc(t: ^testing.T, limit: time.Duration) {
	server, config := connectionTestStandInStart(t, .Freezes)
	config.databaseStatementLimit = limit
	test := connectionTestStart(t, config, 30 * time.Second)
	// A connection in the state a lost one is in: nothing listens on port 1.
	test.worker.conn = pg.connectdb("host=127.0.0.1 port=1")
	success, message := connectionTestAsk(test)
	assert(!success && message == DATABASE_UNAVAILABLE_MESSAGE, message)
	for !sync.atomic_load(&server.served) {
		time.sleep(5 * time.Millisecond)
	}
	start := time.tick_now()
	if limit > 0 {
		thread.join(server.thread) // it ends once the other side has hung up
	}
	DatabaseWorker_deinit(&test.worker)
	took := time.tick_since(start)
	assert(took < 5 * time.Second, fmt.tprintf("expected no wait for PostgreSQL, got %v", took))
}

@(test)
testDatabaseReopenerGivesAFrozenDatabaseUp :: proc(t: ^testing.T) {
	connectionTestFreezeReopener(t, 300 * time.Millisecond)
}

@(test)
testDatabaseReopenerStopsWhileTheDatabaseIsFrozen :: proc(t: ^testing.T) {
	connectionTestFreezeReopener(t, 0)
}

// The listener's own statements end too: at their limit, and at once when the server stops.
@(test)
testDatabaseListenerGivesALISTENUp :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, 30 * time.Second)
	for stopped in ([]bool{false, true}) {
		server, config := connectionTestStandInStart(t, .Freezes)
		conninfo := databaseListenerConninfo(config)
		defer delete(conninfo)
		limit := stopped ? 0 : 300 * time.Millisecond
		stop := stopped
		start := time.tick_now()
		conn, openErr := databaseListenerOpen(conninfo, limit, &stop)
		defer delete(openErr)
		took := time.tick_since(start)
		assert(conn == nil && len(openErr) > 0, "expected no connection that does not LISTEN")
		assert(
			strings.contains(openErr, "did not finish a LISTEN within 300ms") == !stopped,
			fmt.tprintf("expected the limit named unless it was a stop, got %q", openErr),
		)
		assert(
			took >= limit && took < 10 * time.Second,
			fmt.tprintf("expected the LISTEN given up after %v, got %v", limit, took),
		)
		assert(databaseStatementLimits == {}, "expected no limits left behind")
		thread.join(server.thread)
	}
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
	assert(databaseEndSession(second, reused), "expected no session with that start")
	outcome, _ = take(second, 600 * time.Millisecond, &stop)
	assert(outcome == .Refused, "expected a session that started at another time left alone")
	// A server that lost the first session tells it from another server's.
	keyParam := fmt.ctprintf("%d", CONNECTION_TEST_LOCK_KEY)
	for lost in ([][]DatabaseSession{{session}, {reused, {}, session}, {reused, {}}, {}}) {
		holder := databaseServerLockHolder(second, keyParam, lost)
		defer delete(holder.session)
		assert(
			holder.own == slice.contains(lost, session) && len(holder.session) > 0,
			fmt.tprintf("expected the holder told apart from %v, got %v", lost, holder),
		)
	}
	asking, askingErr := databaseReadSession(second)
	assert(len(askingErr) == 0, askingErr)
	defer DatabaseSession_deinit(&asking)
	assert(
		!databaseEndSession(second, asking) && databaseConnectionAlive(second),
		"expected no session to end itself",
	)
	assert(!databaseEndSession(second, session), "expected the first session there still")
	outcome, detail = take(second, 20 * time.Second, &stop)
	assert(
		outcome == .Held,
		fmt.tprintf("expected the lock given back, got %v %q", outcome, detail),
	)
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

// A database of the test's own whose inserts into rooms wait at the gate, and an admin in it.
@(private = "file")
connectionTestGatedStart :: proc(
	t: ^testing.T,
) -> (
	database: ^ConnectionTestDatabase,
	userID: int,
) {
	database = connectionTestDatabaseStart(t)
	// Longer than PostgreSQL takes to end a session, which a new one may wait for.
	database.test.worker.lockWait = 15 * time.Second
	userID = databaseSQLTestCreateUser(database.witness, "connection-test")
	databaseDefaultRoomTestExec(
		database.witness,
		"make the account an admin",
		fmt.tprintf(
			"INSERT INTO user_server_roles (user_id, role_id) " +
			"SELECT %d, id FROM server_roles WHERE name = 'admin'",
			userID,
		),
	)
	databaseDefaultRoomTestExec(database.witness, "make the gate", CONNECTION_TEST_GATE_SQL)
	return database, userID
}

// Closes the gate (pg_advisory_lock) or opens it (pg_advisory_unlock).
@(private = "file")
connectionTestGate :: proc(witness: pg.Conn, function: string) {
	databaseDefaultRoomTestExec(
		witness,
		"open or close the gate",
		fmt.tprintf("SELECT %s(4711)", function),
	)
}

@(private = "file")
connectionTestAskRoom :: proc(
	database: ^ConnectionTestDatabase,
	userID: int,
	name: string,
) -> (
	success: bool,
	message: string,
) {
	return connectionTestAsk(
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
}

@(private = "file")
connectionTestRooms :: proc(conn: pg.Conn, name: string) -> int {
	return connectionTestCount(
		conn,
		fmt.ctprintf("SELECT count(*) FROM rooms WHERE name = '%s'", name),
	)
}

@(private = "file")
connectionTestAwaitRoom :: proc(conn: pg.Conn, name: string) {
	for deadline := time.tick_add(time.tick_now(), 30 * time.Second);
	    connectionTestRooms(conn, name) == 0; {
		assert(time.tick_diff(time.tick_now(), deadline) > 0, "expected the insert committed")
		time.sleep(10 * time.Millisecond)
	}
}

// Once the worker is back, later requests are answered, and nothing is run for the lost one.
@(private = "file")
connectionTestExpectOnce :: proc(
	database: ^ConnectionTestDatabase,
	name: string,
	rooms, runs: int,
) {
	connectionTestAwaitWorker(&database.test.worker)
	// The lost session must have ended before the new one is used, or it could change something
	// after the clients were told that all is well.
	atTheGate := connectionTestCount(
		database.witness,
		"SELECT count(*) FROM pg_locks JOIN pg_database d ON d.oid = database " +
		"WHERE datname = current_database() AND locktype = 'advisory' AND objid = 4711 " +
		"AND NOT granted",
	)
	assert(atTheGate == 0, fmt.tprintf("expected the session of %q ended", name))
	for _ in 0 ..< 3 {
		success, message := connectionTestAsk(database.test)
		assert(success, fmt.tprintf("expected the connection back after %q: %s", name, message))
	}
	stored := connectionTestRooms(database.witness, name)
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
	database, userID := connectionTestGatedStart(t)
	witness := database.witness

	// lose asks for a room whose insert waits at the gate, and cuts the connection there.
	lose :: proc(
		database: ^ConnectionTestDatabase,
		userID: int,
		name: string,
		cut: ConnectionTestCut,
	) {
		cut := cut
		cutter := thread.create_and_start_with_poly_data(&cut, connectionTestCutRun)
		success, message := connectionTestAskRoom(database, userID, name)
		thread.join(cutter)
		thread.destroy(cutter)
		assert(
			!success && message == DATABASE_ANSWER_LOST_MESSAGE,
			fmt.tprintf("expected the outcome of %q unknown, got %v %q", name, success, message),
		)
	}

	// Committed: PostgreSQL finishes the statement after the connection went.
	connectionTestGate(witness, "pg_advisory_lock")
	lose(database, userID, "committed", {database = database, run = 1, close = true})
	assert(connectionTestRooms(witness, "committed") == 0, "expected the insert at the gate still")
	success, message := connectionTestAsk(database.test)
	assert(
		!success && message == DATABASE_UNAVAILABLE_MESSAGE,
		fmt.tprintf("expected the next request refused, got %v %q", success, message),
	)
	connectionTestGate(witness, "pg_advisory_unlock")
	connectionTestAwaitRoom(witness, "committed")
	connectionTestDatabaseAllow(database, true)
	connectionTestExpectOnce(database, "committed", 1, 1)

	// Not committed: the statement still waits at the gate when the server is back, in a session
	// that holds the server lock. The server ends its own session, and the insert with it.
	connectionTestGate(witness, "pg_advisory_lock")
	lose(database, userID, "ended", {database = database, run = 2})
	connectionTestExpectOnce(database, "ended", 0, 2)
	connectionTestGate(witness, "pg_advisory_unlock")
	connectionTestExpectOnce(database, "ended", 0, 2)

	changes, failure := connectionTestMessages(database.test)
	defer delete(changes)
	assert(
		len(changes) == 4 && !changes[0] && changes[1] && !changes[2] && changes[3],
		fmt.tprintf("expected two losses and two returns, got %v %q", changes, failure),
	)
}

// Asks with a statement limit of a few seconds, which the request must pass, and says how long it
// took. The requests after it have a generous one again, so a busy machine fails none of them.
@(private = "file")
connectionTestExpectGivenUp :: proc(
	database: ^ConnectionTestDatabase,
	ask: proc(database: ^ConnectionTestDatabase, data: $T) -> (bool, string),
	data: T,
) {
	LIMIT :: 3 * time.Second
	config := &database.test.config
	config.databaseStatementLimit = LIMIT
	start := time.tick_now()
	success, message := ask(database, data)
	took := time.tick_since(start)
	config.databaseStatementLimit = time.Minute
	assert(
		!success && message == DATABASE_ANSWER_LOST_MESSAGE,
		fmt.tprintf("expected the outcome unknown, got %v %q", success, message),
	)
	// What followed the statement in its transaction did not wait as well.
	assert(
		took >= LIMIT && took < 2 * LIMIT,
		fmt.tprintf("expected the request given up after %v, got %v", LIMIT, took),
	)
}

// #291: PostgreSQL still works on a statement the server has given up. It may finish and commit
// it, but its session holds the server lock until then, so no new session uses the database before
// the outcome is certain; or the new session ends it, and it never happened.
@(test)
testDatabaseWorkerIsNotSurprisedByAStatementItGaveUpAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	database, userID := connectionTestGatedStart(t)
	witness := database.witness
	lockIsFree :: proc(conn: pg.Conn) -> bool {
		stop := false
		outcome, holder, detail := databaseTakeServerLock(conn, DATABASE_SERVER_LOCK_KEY, 0, &stop)
		delete(holder.session)
		delete(detail)
		return outcome == .Held
	}

	// Finished: no new session gets in to end it before the gate opens, as when all of PostgreSQL
	// was frozen and thaws.
	connectionTestGate(witness, "pg_advisory_lock")
	connectionTestDatabaseAllow(database, false)
	connectionTestExpectGivenUp(
		database,
		proc(database: ^ConnectionTestDatabase, userID: int) -> (bool, string) {
			return connectionTestAskRoom(database, userID, "finished")
		},
		userID,
	)
	assert(
		!lockIsFree(witness) && connectionTestRooms(witness, "finished") == 0,
		"expected the statement running still, and its session to hold the server lock",
	)
	connectionTestGate(witness, "pg_advisory_unlock")
	connectionTestAwaitRoom(witness, "finished")
	connectionTestDatabaseAllow(database, true)
	connectionTestExpectOnce(database, "finished", 1, 1)

	// Ended: the statement waits at the gate when the next session comes.
	connectionTestGate(witness, "pg_advisory_lock")
	connectionTestExpectGivenUp(
		database,
		proc(database: ^ConnectionTestDatabase, userID: int) -> (bool, string) {
			return connectionTestAskRoom(database, userID, "ended")
		},
		userID,
	)
	connectionTestExpectOnce(database, "ended", 0, 2)
	connectionTestGate(witness, "pg_advisory_unlock")
	connectionTestExpectOnce(database, "ended", 0, 2)
}

// A transaction is given up as a whole at the statement that passes the limit: here a ban, whose
// second change waits after the first was made.
@(test)
testDatabaseWorkerGivesATransactionUpAsAWholeAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	database, userID := connectionTestGatedStart(t)
	witness := database.witness
	targetID := databaseSQLTestCreateUser(witness, "connection-target")
	// An encrypted room that has lost its member log's entry, so the log counts as damaged: the ban
	// cannot change it and notes its name in the moderation log, with a statement of its own.
	databaseDefaultRoomTestExec(
		witness,
		"make a room whose log is damaged, and let the note wait at the gate",
		fmt.tprintf(
			"WITH room AS (INSERT INTO rooms (name, access, encrypted, log_version) " +
			"VALUES ('damaged', 3, true, 1) RETURNING id) " +
			"INSERT INTO room_members (room_id, user_id) SELECT id, %d FROM room; " +
			"CREATE TRIGGER connection_test_note BEFORE UPDATE ON moderation_log FOR EACH ROW " +
			"EXECUTE FUNCTION connection_test_gate()",
			targetID,
		),
	)
	ban :: proc(database: ^ConnectionTestDatabase, targetID: int) -> (bool, string) {
		adminID := connectionTestCount(
			database.witness,
			"SELECT id FROM users WHERE nickname LIKE 'connection-test%'",
		)
		return connectionTestAsk(
			database.test,
			common.DatabaseAdminUserRequest {
				action = .Ban,
				actorUserId = adminID,
				targetUserId = targetID,
				banned = true,
				reason = "testing",
			},
		)
	}
	state := fmt.ctprintf(
		"SELECT (SELECT count(*) FROM users WHERE id = %d AND banned_at IS NOT NULL) + " +
		"(SELECT count(*) FROM moderation_log WHERE target_user_id = %d)",
		targetID,
		targetID,
	)
	runs := connectionTestCount(witness, CONNECTION_TEST_RUNS_SQL)
	connectionTestGate(witness, "pg_advisory_lock")
	connectionTestExpectGivenUp(database, ban, targetID)
	assert(
		connectionTestCount(witness, CONNECTION_TEST_RUNS_SQL) == runs + 1,
		"expected the ban to have reached its second change",
	)
	connectionTestAwaitWorker(&database.test.worker)
	assert(connectionTestCount(witness, state) == 0, "expected nothing left of the ban")
	connectionTestGate(witness, "pg_advisory_unlock")
	success, message := ban(database, targetID)
	assert(success, message)
	assert(connectionTestCount(witness, state) == 2, "expected the next ban carried out")
}

// Protocol 50's requests are transactions as well: a device list with what follows from it, and a
// sign-in that brings lists, here one that makes the account. Given up after the first change,
// nothing of them is left, and the same request works afterwards.
@(test)
testDatabaseWorkerGivesDeviceListsUpAsAWholeAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	database, _ := connectionTestGatedStart(t)
	witness := database.witness
	ask :: proc(
		database: ^ConnectionTestDatabase,
		request: common.DatabaseQueryRequest,
	) -> (
		bool,
		string,
	) {
		return connectionTestAsk(database.test, request)
	}
	signIn :: proc(
		nickname: string,
		key: DevicesTestKey,
		lists: ..[]u8,
	) -> common.DatabaseQueryRequest {
		return common.DatabaseUserIdentityRequest {
			nickname = nickname,
			publicKey = key.public,
			deviceKey = key.device,
			deviceLists = devicesTestLists(..lists),
		}
	}
	alice, bob, phone := devicesTestKey(), devicesTestKey(), devicesTestKey()
	success, message := ask(database, signIn("device-alice", alice))
	assert(success, message)
	aliceID := connectionTestCount(
		witness,
		"SELECT id FROM users WHERE nickname = 'device-alice'",
	)
	databaseDefaultRoomTestExec(
		witness,
		"let the devices of a list wait at the gate",
		"CREATE TRIGGER connection_test_devices BEFORE INSERT ON user_devices FOR EACH ROW " +
		"WHEN (NEW.added_at > 0) EXECUTE FUNCTION connection_test_gate()",
	)
	withPhone :: proc(account, phone: DevicesTestKey) -> []u8 {
		return devicesTestList(
			account,
			DEVICES_TEST_CREATED,
			{account.device, DEVICES_TEST_CREATED, 0},
			{phone.device, DEVICES_TEST_CREATED, 0},
		)
	}
	cases := []struct {
		request: common.DatabaseQueryRequest,
		state:   cstring, // what it stores: a list and two devices, and bob's account
		stored:  int,
	} {
		{
			common.DatabaseDevicesRequest {
				action = .Store,
				requesterUserId = aliceID,
				accountKey = alice.public,
				lists = devicesTestLists(withPhone(alice, phone)),
			},
			"SELECT (SELECT count(*) FROM user_device_lists) + " +
			"(SELECT count(*) FROM user_devices WHERE added_at > 0)",
			3,
		},
		{
			signIn("device-bob", bob, withPhone(bob, phone)),
			"SELECT (SELECT count(*) FROM users WHERE nickname = 'device-bob') + " +
			"(SELECT count(*) FROM user_device_lists l JOIN users u ON u.id = l.user_id " +
			"WHERE u.nickname = 'device-bob')",
			2,
		},
	}
	for c in cases {
		runs := connectionTestCount(witness, CONNECTION_TEST_RUNS_SQL)
		connectionTestGate(witness, "pg_advisory_lock")
		connectionTestExpectGivenUp(database, ask, c.request)
		assert(
			connectionTestCount(witness, CONNECTION_TEST_RUNS_SQL) == runs + 1,
			"expected the request to have reached the devices",
		)
		connectionTestAwaitWorker(&database.test.worker)
		left := connectionTestCount(witness, c.state)
		assert(left == 0, fmt.tprintf("expected nothing left of the request, got %d", left))
		connectionTestGate(witness, "pg_advisory_unlock")
		success, message = ask(database, c.request)
		assert(success, message)
		stored := connectionTestCount(witness, c.state)
		assert(stored == c.stored, fmt.tprintf("expected %d rows, got %d", c.stored, stored))
	}
}

// Deleting a room takes as long as its messages need, which may be more than one statement's time.
@(test)
testDatabaseWorkerLetsALongRequestFinishAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	database, userID := connectionTestGatedStart(t)
	databaseDefaultRoomTestExec(
		database.witness,
		"make a room that takes long to delete",
		"INSERT INTO rooms (name) VALUES ('large'); " +
		"CREATE FUNCTION connection_test_slow() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN " +
		"PERFORM pg_sleep(1.5); RETURN OLD; END $$; " +
		"CREATE TRIGGER connection_test_slow BEFORE DELETE ON rooms FOR EACH ROW " +
		"EXECUTE FUNCTION connection_test_slow()",
	)
	roomID := connectionTestCount(database.witness, "SELECT id FROM rooms WHERE name = 'large'")
	database.test.config.databaseStatementLimit = time.Second
	success, message := connectionTestAsk(
		database.test,
		common.DatabaseDeleteRoomRequest{actorUserId = userID, roomId = roomID},
	)
	assert(success, message)
	assert(connectionTestRooms(database.witness, "large") == 0, "expected the room deleted")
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

// Drives the worker while its reopener waits for the server lock. It must not give up.
@(private = "file")
connectionTestExpectWaits :: proc(database: ^ConnectionTestDatabase) {
	success, message := connectionTestAsk(database.test)
	assert(
		!database.test.worker.failed && !success && message == DATABASE_UNAVAILABLE_MESSAGE,
		fmt.tprintf("expected the server to wait, got %v %q", success, message),
	)
	time.sleep(20 * time.Millisecond)
}

// PostgreSQL cannot end the session the server lost, as when a disk hangs. There is no second
// server, so this one waits, much longer than it would for one, and goes on once the session is
// gone.
@(test)
testDatabaseWorkerWaitsForItsOwnSessionAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	database, userID := connectionTestGatedStart(t)
	database.test.worker.lockWait = 600 * time.Millisecond
	// New sessions find this function first when they ask PostgreSQL to end the old one.
	databaseDefaultRoomTestExec(
		database.witness,
		"let nobody end a session",
		fmt.tprintf(
			"CREATE SCHEMA powerless; CREATE FUNCTION powerless.pg_terminate_backend(integer) " +
			"RETURNS boolean LANGUAGE sql AS 'SELECT true'; " +
			"ALTER DATABASE %s SET search_path = powerless, pg_catalog, public",
			database.name,
		),
	)
	connectionTestGate(database.witness, "pg_advisory_lock")
	connectionTestExpectGivenUp(
		database,
		proc(database: ^ConnectionTestDatabase, userID: int) -> (bool, string) {
			return connectionTestAskRoom(database, userID, "hung")
		},
		userID,
	)
	for start := time.tick_now(); time.tick_since(start) < 3 * time.Second; {
		connectionTestExpectWaits(database)
	}
	connectionTestGate(database.witness, "pg_advisory_unlock")
	connectionTestExpectOnce(database, "hung", 1, 1)
}

// The server gives a new session up too when PostgreSQL stops answering on it, and by then that
// session may hold the server lock. The next one ends it, and takes it for no other server's.
@(test)
testDatabaseReopenerKnowsItsOwnSessionsAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	database := connectionTestDatabaseStart(t)
	worker := &database.test.worker
	worker.lockWait = 600 * time.Millisecond
	database.test.config.databaseStatementLimit = 2 * time.Second
	// The first thing a new session reads once it holds the lock.
	databaseDefaultRoomTestExec(
		database.witness,
		"let nobody read the schema's version",
		"BEGIN; LOCK TABLE schema_migrations IN ACCESS EXCLUSIVE MODE",
	)
	linux.shutdown(linux.Fd(pg.socket(worker.conn)), .RDWR)
	sessions: [3]int
	for &session, index in sessions {
		for session == 0 || slice.contains(sessions[:index], session) {
			connectionTestExpectWaits(database)
			session = connectionTestCount(
				database.witness,
				"SELECT COALESCE(max(pid), 0) FROM pg_locks WHERE NOT granted " +
				"AND relation = 'schema_migrations'::regclass",
			)
		}
	}
	databaseDefaultRoomTestExec(database.witness, "let it be read again", "COMMIT")
	connectionTestAwaitWorker(worker)
	success, message := connectionTestAsk(database.test)
	assert(success, message)
}

// Ends the worker's session and starts another worker on the database, as a server that is
// started again would, with a list of migrations of its own.
@(private = "file")
connectionTestStartAgain :: proc(
	database: ^ConnectionTestDatabase,
	migrations: []DatabaseMigration,
	stop: ^bool,
) -> string {
	test := database.test
	DatabaseWorker_deinit(&test.worker)
	test.worker = DatabaseWorker_init(&test.config, test.h.databaseEndpoint)
	test.worker.migrations = migrations
	return databaseWorkerStart(&test.worker, stop)
}

// The production migrations and one more that runs sql, in the temp allocator.
@(private = "file")
connectionTestMigrationsAnd :: proc(name, sql: string) -> []DatabaseMigration {
	migrations := make([]DatabaseMigration, len(DATABASE_MIGRATIONS) + 1, context.temp_allocator)
	copy(migrations, DATABASE_MIGRATIONS[:])
	migrations[len(DATABASE_MIGRATIONS)] = {
		version = len(DATABASE_MIGRATIONS) + 1,
		name    = name,
		sql     = sql,
	}
	return migrations
}

// The next message of a worker's start to main; ok is false when there is none.
@(private = "file")
connectionTestStartMessage :: proc(test: ^ConnectionTest) -> (msg: Message, ok: bool) {
	received, err := IPC_Client_poll(test.h.pm.config.mainEndpoint)
	return received, err == nil
}

// Main hears of every migration before it runs and once they are committed (#327), so that its
// limit does not end a slow one. Neither do PostgreSQL's own limits, which are back after them.
@(test)
testDatabaseWorkerReportsItsMigrationsAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	expectMigrations :: proc(test: ^ConnectionTest, migrations: []DatabaseMigration) {
		for migration in migrations {
			msg, ok := connectionTestStartMessage(test)
			started, isStarted := msg.(DatabaseMigrationStarted)
			assert(
				ok &&
				isStarted &&
				started.version == migration.version &&
				started.name == migration.name,
				fmt.tprintf("expected migration %d to begin, got %v", migration.version, msg),
			)
		}
		msg, ok := connectionTestStartMessage(test)
		_, isCommitted := msg.(DatabaseMigrationsCommitted)
		assert(ok && isCommitted, fmt.tprintf("expected the migrations committed, got %v", msg))
		msg, ok = connectionTestStartMessage(test)
		assert(!ok, fmt.tprintf("expected nothing more, got %v", msg))
	}
	database := connectionTestDatabaseStart(t)
	expectMigrations(database.test, DATABASE_MIGRATIONS[:])

	databaseDefaultRoomTestExec(
		database.control,
		"limit the statements and transactions of new sessions",
		fmt.tprintf(
			"ALTER DATABASE %s SET statement_timeout = '1s'; " +
			"ALTER DATABASE %s SET transaction_timeout = '1s'",
			database.name,
			database.name,
		),
	)
	stop := false
	migrations := connectionTestMigrationsAnd("slow", "SELECT pg_sleep(1.5)")
	startErr := connectionTestStartAgain(database, migrations, &stop)
	assert(len(startErr) == 0, startErr)
	expectMigrations(database.test, migrations[len(DATABASE_MIGRATIONS):])
	for show in ([]cstring{"SHOW statement_timeout", "SHOW transaction_timeout"}) {
		limit := databaseDefaultRoomTestValue(database.test.worker.conn, show)
		defer delete(limit)
		assert(limit == "1s", fmt.tprintf("%s: expected the operator's 1s, got %q", show, limit))
	}

	// Nothing to migrate, nothing to report: main's limit runs from the start.
	startErr = connectionTestStartAgain(database, migrations, &stop)
	assert(len(startErr) == 0, startErr)
	msg, ok := connectionTestStartMessage(database.test)
	assert(!ok, fmt.tprintf("expected nothing reported, got %v", msg))
}

// A server that is stopped while a migration runs does not wait for it. PostgreSQL, still busy
// with it, notices, undoes it and gives the server lock back in time for the next start.
@(test)
testDatabaseWorkerStopsASlowMigrationAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	Stopper :: struct {
		database: ^ConnectionTestDatabase,
		stop:     bool,
		stopped:  time.Tick,
	}
	stopper := Stopper {
		database = connectionTestDatabaseStart(t),
	}
	database := stopper.database
	migrations := connectionTestMigrationsAnd(
		"endless",
		"CREATE TABLE migration_leftover (id INT); SELECT pg_sleep(80)",
	)
	// Until the start returns, the witness is this thread's.
	stopping := thread.create_and_start_with_poly_data(&stopper, proc(stopper: ^Stopper) {
			for connectionTestCount(
				    stopper.database.witness,
				    "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() " +
				    "AND wait_event = 'PgSleep'",
			    ) ==
			    0 {
				time.sleep(20 * time.Millisecond)
			}
			stopper.stopped = time.tick_now()
			sync.atomic_store(&stopper.stop, true)
		})
	startErr := connectionTestStartAgain(database, migrations, &stopper.stop)
	defer delete(startErr)
	thread.join(stopping)
	thread.destroy(stopping)
	took := time.tick_since(stopper.stopped)
	assert(
		strings.contains(startErr, "(endless) failed") && took < 10 * time.Second,
		fmt.tprintf("expected the migration given up at once, got %q after %v", startErr, took),
	)

	stop := false
	nextErr := connectionTestStartAgain(database, DATABASE_MIGRATIONS[:], &stop)
	assert(len(nextErr) == 0, nextErr)
	left := connectionTestCount(
		database.witness,
		"SELECT count(*) FROM pg_class WHERE relname = 'migration_leftover'",
	)
	assert(left == 0, "expected nothing left of the migration")
}
