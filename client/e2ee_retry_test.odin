package client

import "core:fmt"
import "core:testing"

// Client tests for trying key requests again (#285, e2ee_retry.odin): the pauses, and helpers the
// tests of the features that wait use (e2ee_test.odin, direct_messages_e2ee_test.odin,
// room_chains_test.odin, room_log_test.odin). No test sleeps: State.e2eeNowOverrideMS is the
// clock.

// What the server answers every request while it has no database connection (#276).
E2EE_RETRY_TEST_REFUSAL ::
	"The server cannot reach its database right now; try again in a moment"
E2EE_RETRY_TEST_START_MS :: 1_000_000

// A digest bridge that takes every request and answers nothing, for tests whose states sign in
// more than once.
testDigestsBridgeTakesAll :: proc(transport: ^ClientServerTransport, userIDs: []int) -> bool {
	return true
}

// The longest pause after this many failures in a row (1 for the first).
e2eeRetryTestPauseMS :: proc(failures: int) -> i64 {
	delay := E2EE_RETRY_DELAYS_MS[clamp(failures - 1, 0, len(E2EE_RETRY_DELAYS_MS) - 1)]
	return delay + i64(f64(delay) * E2EE_RETRY_JITTER_FRACTION)
}

// Moves state's clock and runs what the frame loop runs.
e2eeRetryTestAdvance :: proc(state: ^State, ms: i64) {
	state.e2eeNowOverrideMS += ms
	State_e2eeTick(state)
	State_roomChainsTick(state)
}

// The server refuses a request without saying which.
e2eeRetryTestRefuse :: proc(state: ^State, serverID: int, text := E2EE_RETRY_TEST_REFUSAL) {
	State_transportProtocolError(state, serverID, text)
}

@(test)
testRetryPausesGrowAndHaveARandomPart :: proc(t: ^testing.T) {
	retry: E2EERetry
	now := i64(E2EE_RETRY_TEST_START_MS)
	assert(!E2EERetry_paused(retry, now), "expected no pause before a failure")
	expected := [?]i64{2_000, 5_000, 15_000, 30_000, 60_000, 60_000, 60_000}
	for delay, index in expected {
		E2EERetry_failed(&retry, now, 0)
		assert(
			retry.dueMS == now + delay && retry.failures == index + 1,
			fmt.tprintf("expected pause %d to be %d ms, got %v", index + 1, delay, retry),
		)
		assert(
			E2EERetry_paused(retry, retry.dueMS - 1) && !E2EERetry_paused(retry, retry.dueMS),
			"expected the pause to end when it is due",
		)
		now = retry.dueMS
	}
	E2EERetry_failed(&retry, now, 0.999)
	assert(
		retry.dueMS > now + 89_000 && retry.dueMS < now + 90_000,
		fmt.tprintf("expected at most half the pause on top, got %d", retry.dueMS - now),
	)

	// Sooner: never closer to the failure than the first pause, never later than before.
	E2EERetry_sooner(&retry, now + 500, 0)
	assert(retry.dueMS == now + 2_000, "expected the first pause after the failure")
	E2EERetry_sooner(&retry, now + 500, 0.9)
	assert(retry.dueMS == now + 2_000, "expected a nearer time kept")
	E2EERetry_failed(&retry, now, 0)
	E2EERetry_sooner(&retry, now + 10_000, 0)
	assert(retry.dueMS == now + 10_000, "expected now, once the first pause has passed")
	E2EERetry_sooner(&retry, now + 20_000, 0)
	assert(retry.dueMS == now + 10_000, "expected a pause that is over left alone")
	retry = {}
	E2EERetry_sooner(&retry, now, 0)
	assert(retry == {}, "expected nothing to bring forward without a failure")
}
