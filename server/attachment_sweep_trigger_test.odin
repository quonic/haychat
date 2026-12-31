package server

import "../common"
import "core:fmt"
import "core:sys/posix"
import "core:testing"
import "core:time"

_ :: posix

@(private = "file")
sweepTriggerTick :: proc(h: ^RouterTestHarness, now: time.Tick) {
	MainRouterState_attachmentsTick(&h.pm, &h.state, now)
}

// The tick started exactly the passes in wanted, in this order. Answers a sweep, which found
// nothing, so the next one may run.
@(private = "file")
sweepTriggerExpect :: proc(
	h: ^RouterTestHarness,
	wanted: []common.DatabaseAttachmentAction,
	loc := #caller_location,
) {
	for action in wanted {
		query := routerPollDatabaseQuery(h)
		request := query.request.(common.DatabaseAttachmentRequest)
		assert(
			request.action == action,
			fmt.tprintf("expected %v, got %v", action, request.action),
			loc,
		)
		assert(request.beforeId == 0, "expected a pass that begins with the newest", loc)
		IPC__database_query_request_deinit(query.request)
		if action == .Sweep {
			sweepTriggerAnswer(h, query.request_id)
		}
	}
	routerTestExpectNoDatabaseQuery(h, "expected no further pass")
}

@(private = "file")
sweepTriggerAnswer :: proc(h: ^RouterTestHarness, requestID: u64) {
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		requestID,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseAttachmentResult{action = .Sweep, outcome = .Applied},
		},
	)
}

// The timer the trigger makes due: both passes at the first tick, then once an hour.
@(test)
testAttachmentPassesRunAtStartupAndHourly :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	both := []common.DatabaseAttachmentAction{.Sweep, .TombstoneFiles}
	start := time.tick_now()
	sweepTriggerTick(&h, start)
	sweepTriggerExpect(&h, both)
	sweepTriggerTick(&h, time.tick_add(start, ATTACHMENT_SWEEP_INTERVAL - time.Second))
	sweepTriggerExpect(&h, nil)
	sweepTriggerTick(&h, time.tick_add(start, ATTACHMENT_SWEEP_INTERVAL))
	sweepTriggerExpect(&h, both)
}

// Normal builds have no trigger at all: not a refused one, no procedure of it exists.
@(test)
testAttachmentSweepTriggerIsAbsentFromNormalBuilds :: proc(t: ^testing.T) {
	testing.expect(
		t,
		#defined(attachmentSweepTriggerRegister) == HAYCHAT_TEST_SWEEP,
		"expected the handler only in a HAYCHAT_TEST_SWEEP build",
	)
	testing.expect(
		t,
		#defined(attachmentSweepTriggerTake) == HAYCHAT_TEST_SWEEP,
		"expected the request only in a HAYCHAT_TEST_SWEEP build",
	)
}

// check.sh runs this one in a HAYCHAT_TEST_SWEEP build: SIGUSR1 makes the next tick run the
// passes once, and a sweep that is in flight is waited for.
@(test)
testAttachmentSweepTriggerRunsTheHourlyPasses :: proc(t: ^testing.T) {
	when HAYCHAT_TEST_SWEEP {
		routerTestLock(t)
		h := routerTestHarness_init()
		defer routerTestHarness_deinit(&h)
		both := []common.DatabaseAttachmentAction{.Sweep, .TombstoneFiles}
		attachmentSweepTriggerRegister()
		start := time.tick_now()
		sweepTriggerTick(&h, start)
		sweepTriggerExpect(&h, both)
		sweepTriggerTick(&h, time.tick_add(start, time.Second))
		sweepTriggerExpect(&h, nil)

		assert(posix.raise(.SIGUSR1) == .OK, "expected the signal raised")
		sweepTriggerTick(&h, time.tick_add(start, 2 * time.Second))
		sweepTriggerExpect(&h, both)
		sweepTriggerTick(&h, time.tick_add(start, 3 * time.Second))
		sweepTriggerExpect(&h, nil)

		// The hour counts from the requested pass.
		sweepTriggerTick(&h, time.tick_add(start, ATTACHMENT_SWEEP_INTERVAL + time.Second))
		sweepTriggerExpect(&h, nil)

		// Requested while a sweep is in flight: the tombstone pass runs, the sweep after the
		// answer.
		assert(posix.raise(.SIGUSR1) == .OK, "expected the signal raised")
		sweepTriggerTick(&h, time.tick_add(start, ATTACHMENT_SWEEP_INTERVAL + 2 * time.Second))
		sweep := routerPollDatabaseQuery(&h)
		IPC__database_query_request_deinit(sweep.request)
		sweepTriggerExpect(&h, {.TombstoneFiles})
		assert(posix.raise(.SIGUSR1) == .OK, "expected the signal raised")
		sweepTriggerTick(&h, time.tick_add(start, ATTACHMENT_SWEEP_INTERVAL + 3 * time.Second))
		sweepTriggerExpect(&h, {.TombstoneFiles})
		sweepTriggerAnswer(&h, sweep.request_id)
		sweepTriggerTick(&h, time.tick_add(start, ATTACHMENT_SWEEP_INTERVAL + 4 * time.Second))
		sweepTriggerExpect(&h, {.Sweep})

		// A tombstone pass between two pages begins again with the newest, and the removal log's
		// pass runs too.
		h.pm.config.attachmentRemovalLogDays = 30
		later := time.tick_add(start, ATTACHMENT_SWEEP_INTERVAL + 5 * time.Second)
		h.state.attachments.nextRemovalPrune = time.tick_add(later, time.Hour)
		h.state.attachments.tombstonePassBefore = 50
		sweepTriggerTick(&h, later)
		sweepTriggerExpect(&h, nil)
		assert(posix.raise(.SIGUSR1) == .OK, "expected the signal raised")
		sweepTriggerTick(&h, time.tick_add(later, time.Second))
		sweepTriggerExpect(&h, {.Sweep, .TombstoneFiles, .PruneRemovals})
	}
}
