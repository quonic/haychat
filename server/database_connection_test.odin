package server

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "pg"

// The server lock and the worker's connection (#74, #276, database_connection.odin). The tests
// against PostgreSQL share the live proof's database with its running server, which holds the real
// lock, so they fight over keys of their own.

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

// The messages the worker sent main, in order; other messages fail the test.
@(private = "file")
connectionTestMessages :: proc(h: ^RouterTestHarness) -> (changes: [dynamic]bool, failure: string) {
	for {
		msg, err := IPC_Client_poll(h.pm.config.mainFd)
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
connectionTestAsk :: proc(worker: ^DatabaseWorker) -> (success: bool, message: string) {
	response := databaseWorkerAnswer(worker, common.DatabaseRestrictedUsersRequest{})
	defer IPC__database_query_response_deinit(response)
	return response.success, fmt.tprint(response.message)
}

// Without a connection every request is refused at once, whatever the attempts to open one do,
// and the router hears of the loss once.
@(test)
testDatabaseWorkerRefusesEverythingWithoutAConnection :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	// Nothing listens on port 1.
	config := ServerConfig {
		databaseURL  = "127.0.0.1",
		databasePort = 1,
		databaseUser = "haychat",
		databaseName = "haychat",
	}
	worker := DatabaseWorker_init(&config, h.databaseFd)
	defer DatabaseWorker_deinit(&worker)
	conninfo := databaseRuntimeConninfo(config)
	defer delete(conninfo)
	worker.conn = pg.connectdb(conninfo) // a connection in the state a lost one is in
	assert(worker.conn != nil && pg.status(worker.conn) != .Ok, "expected no server on port 1")

	start := time.tick_now()
	for _ in 0 ..< 200 {
		success, message := connectionTestAsk(&worker)
		assert(
			!success && message == DATABASE_UNAVAILABLE_MESSAGE,
			fmt.tprintf("expected every request refused, got %v %q", success, message),
		)
	}
	assert(time.tick_since(start) < 5 * time.Second, "expected the refusals not to wait")
	changes, failure := connectionTestMessages(&h)
	defer delete(changes)
	assert(
		len(changes) == 1 && !changes[0] && failure == "",
		fmt.tprintf("expected the loss reported once, got %v %q", changes, failure),
	)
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
		outcome, detail := databaseTakeServerLock(conn, CONNECTION_TEST_LOCK_KEY, limit, stop)
		defer delete(detail)
		return outcome, fmt.tprint(detail)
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
	refusal := databaseServerLockRefusal(databaseSQLTestConfig(), detail)
	defer delete(refusal)
	assert(strings.contains(refusal, "another HayChat server is running"), refusal)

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
	databaseEndSession(
		second,
		{backendPID = session.backendPID, backendStart = "2001-01-01 00:00:00+00"},
	)
	outcome, _ = take(second, 600 * time.Millisecond, &stop)
	assert(outcome == .Refused, "expected a session that started at another time left alone")
	databaseEndSession(second, session)
	outcome, detail = take(second, 20 * time.Second, &stop)
	assert(outcome == .Held, fmt.tprintf("expected the lock given back, got %v %q", outcome, detail))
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
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	config := databaseSQLTestConfig()
	worker := DatabaseWorker_init(&config, h.databaseFd)
	worker.lockKey = CONNECTION_TEST_WORKER_LOCK_KEY
	worker.lockWait = time.Second
	defer DatabaseWorker_deinit(&worker)
	stop := false
	startErr := databaseWorkerStart(&worker, &stop)
	assert(len(startErr) == 0, startErr)
	other := databaseSQLTestOpen(t)
	outcome, detail := databaseTakeServerLock(other, worker.lockKey, 0, &stop)
	delete(detail)
	assert(outcome == .Refused, "expected the worker to hold the lock from its start")

	end :: proc(conn: pg.Conn, pid: int) {
		databaseDefaultRoomTestExec(
			conn,
			"end the worker's session",
			fmt.tprintf("SELECT pg_terminate_backend(%d)", pid),
		)
	}
	firstPID := worker.session.backendPID
	success, message := connectionTestAsk(&worker)
	assert(success, message)
	end(other, firstPID)
	deadline := time.tick_add(time.tick_now(), 30 * time.Second)
	refused := false
	for {
		success, message = connectionTestAsk(&worker)
		if !success {
			refused = true
			assert(
				message == DATABASE_UNAVAILABLE_MESSAGE || message == DATABASE_ANSWER_LOST_MESSAGE,
				fmt.tprintf("expected the outage named, got %q", message),
			)
		} else if refused {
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
	outcome, detail = databaseTakeServerLock(other, worker.lockKey, 0, &stop)
	delete(detail)
	assert(outcome == .Refused, "expected the new session to hold the lock")
	changes, failure := connectionTestMessages(&h)
	assert(
		len(changes) == 2 && !changes[0] && changes[1] && failure == "",
		fmt.tprintf("expected the loss and the return reported, got %v %q", changes, failure),
	)
	delete(changes)

	// PostgreSQL hands the lock to whoever already waits for it. Asked without waiting for the
	// answer, which only comes once the worker's session is gone.
	thief := databaseSQLTestOpen(t)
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
		databaseWorkerTick(&worker)
		assert(time.tick_diff(time.tick_now(), deadline) > 0, "expected the worker to give up")
		time.sleep(20 * time.Millisecond)
	}
	success, message = connectionTestAsk(&worker)
	assert(!success && message == DATABASE_UNAVAILABLE_MESSAGE, "expected requests refused still")
	changes, failure = connectionTestMessages(&h)
	defer delete(changes)
	defer delete(failure)
	assert(
		len(changes) == 1 &&
		strings.contains(failure, "another HayChat server is running") &&
		strings.contains(failure, fmt.tprintf("session %d from ", pg.backend_pid(thief))),
		fmt.tprintf("expected the server told to stop and why, got %v %q", changes, failure),
	)
}
