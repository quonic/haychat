package client

import "../common"
import "core:fmt"
import "core:math/rand"
import "core:time"

// Trying key requests again (#285): the fetches of accounts' bundles and the digest request at
// sign-in (e2ee_state.odin), encrypted rooms' member logs (room_log.odin), and the distribution
// of a room's sender chain and the fetch of its envelopes (room_chains.odin). The last three
// share the pauses below (E2EERetry); how accounts' keys are asked for again is in this file.
//
// - Nothing that waits for a key waits for one request. What was asked for stays wanted
//   (E2EEUser.wanted, digestWanted) until the server answers it, and an answer that says there
//   is no bundle is an answer: only a request that got none is sent again.
// - A request failed when the server refused something while it was on its way (a refusal does
//   not name the request, so an unrelated one counts too, and the answer that still arrives
//   settles it), or when the transport did not take it. What the refusal says does not matter
//   here, so the server's sentences about its database (#276) need no list.
// - Requests for bundles and digests also failed when no answer came for
//   E2EE_KEY_ANSWER_TIMEOUT_MS. Member logs and a room's envelopes have no such limit: they wait
//   for the answer, the refusal or the end of the session. The server answers or refuses each,
//   and one that is only slow would get the envelopes, which are large, a second time.
// - After a failure no key request goes to that server until a pause passed, whoever asks
//   (E2EE_RETRY_DELAYS_MS, then its last value for as long as something is wanted). Then
//   everything wanted goes out together, in batches. The pause gets a random part, so that the
//   clients of a server that was in trouble do not all come back in the same moment.
// - A sign that the server works again (the user list, which it also sends once its lost database
//   connection is back, or a key that somebody published), or the user sending another message,
//   brings the next try forward, but never closer than the first pause to the last failure
//   (E2EERetry_sooner).
// - A new session starts with no pause, and asks at once for what is still wanted.
//
// Pauses are measured on a clock that never jumps; tests set State.e2eeNowOverrideMS.

E2EE_RETRY_DELAYS_MS := [?]i64{2_000, 5_000, 15_000, 30_000, 60_000}
// The random part of a pause: at most this share of it, on top.
E2EE_RETRY_JITTER_FRACTION :: 0.5
// No answer about a bundle or a digest for this long, counted from the last request or answer.
E2EE_KEY_ANSWER_TIMEOUT_MS :: 20_000
// After this many failures in a row, whoever waits is told that it takes longer.
E2EE_RETRY_NOTE_AFTER :: 3

DIRECT_KEY_RETRY_FORMAT ::
	"Still waiting for %s's encryption key from the server. HayChat keeps trying."
DIRECT_KEY_RETRY_QUEUED_FORMAT ::
	"Still waiting for %s's encryption key from the server. Your message goes out by itself."
ROOM_KEY_RETRY_TEXT ::
	"Still waiting for encryption keys from the server. Your message goes out by itself."

// The pause after failures in a row.
E2EERetry :: struct {
	failures: int, // since the last time nothing was left to wait for
	failedMS: i64, // when the last one happened
	dueMS:    i64, // nothing is tried before this; 0 without a pause
}

// random is 0 <= random < 1 (tests pass their own).
E2EERetry_failed :: proc(retry: ^E2EERetry, nowMS: i64, random: f64) {
	delay := E2EE_RETRY_DELAYS_MS[min(retry.failures, len(E2EE_RETRY_DELAYS_MS) - 1)]
	retry.failures += 1
	retry.failedMS = nowMS
	retry.dueMS = nowMS + delay + i64(f64(delay) * E2EE_RETRY_JITTER_FRACTION * random)
}

E2EERetry_paused :: proc(retry: E2EERetry, nowMS: i64) -> bool {
	return nowMS < retry.dueMS
}

// Brings the next try forward to the first pause after the last failure, or to now when that
// has passed, plus the random part. Never makes the pause longer.
E2EERetry_sooner :: proc(retry: ^E2EERetry, nowMS: i64, random: f64) {
	if !E2EERetry_paused(retry^, nowMS) {
		return
	}
	delay := E2EE_RETRY_DELAYS_MS[0]
	earliest := max(nowMS, retry.failedMS + delay)
	retry.dueMS = min(
		retry.dueMS,
		earliest + i64(f64(delay) * E2EE_RETRY_JITTER_FRACTION * random),
	)
}

State_e2eeNowMS :: proc(state: ^State) -> i64 {
	if state.e2eeNowOverrideMS != 0 {
		return state.e2eeNowOverrideMS
	}
	return i64(time.tick_diff({}, time.tick_now()) / time.Millisecond)
}

// Every key request on its way to e2ee's server counts as failed: what it asked for stays
// wanted, and the pause starts.
@(private = "file")
State_e2eeKeyRequestsFailed :: proc(state: ^State, e2ee: ^ServerE2EEState) {
	for &user in e2ee.users {
		user.fetching = false
		user.digestFetching = false
		user.listsFetching = false
	}
	e2ee.keysWaitingSinceMS = 0
	E2EERetry_failed(&e2ee.keyRetry, State_e2eeNowMS(state), rand.float64())
}

// ENCRYPTION_KEY_RATE_MESSAGE (protocol 49): the account changed its key too often, and the server
// gives back one change a minute. This profile's bundle goes out again then (State_e2eeTick);
// until it is there, others seal to the key the server has. Nothing else is concerned.
State_e2eePublishRefusedForNow :: proc(state: ^State, serverID: int) {
	if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
		state.e2ee[index].publishRetryMS =
			State_e2eeNowMS(state) + common.ENCRYPTION_KEY_RETRY_SECONDS * 1000
	}
}

// ENCRYPTION_KEY_LISTS_MESSAGE (protocol 50, #86): this device's bundle names a list that the
// server does not have, or lacks a removal that it has. The server is asked for the account's keys
// after the first pause, so that one that goes on refusing is not asked without end. Its answer
// brings what is missing here, what it lacks goes to it, and then the bundle goes out again
// (State_e2eeOwnListsChanged).
State_e2eePublishRefusedForLists :: proc(state: ^State, serverID: int) {
	if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
		e2ee := &state.e2ee[index]
		e2ee.published = false
		if !E2EERetry_paused(e2ee.keyRetry, State_e2eeNowMS(state)) {
			E2EERetry_failed(&e2ee.keyRetry, State_e2eeNowMS(state), rand.float64())
		}
		State_ownListsRefused(state, serverID)
	}
}

// The server goes on refusing what is sealed to this profile's own key (room_chains.odin): the
// bundle goes out again (State_e2eeTick) once the server gives back a change, or after as long
// when it did not say that the changes are used up. Returns when that is.
State_e2eePublishLater :: proc(state: ^State, serverID: int) -> i64 {
	e2ee := State_e2eeServer(state, serverID)
	nowMS := State_e2eeNowMS(state)
	if e2ee.publishRetryMS <= nowMS {
		e2ee.publishRetryMS = nowMS + common.ENCRYPTION_KEY_RETRY_SECONDS * 1000
	}
	return e2ee.publishRetryMS
}

// Protocol errors do not say which request failed, so the key requests in flight count as failed
// and are sent again after a pause. The publish is not repeated: a refused bundle ("Invalid
// encryption key") would be refused again, but for one that is older than the server's
// (State_e2eePublishAsNewer). Nor is an upload of a contact's device lists: the next answer that
// lacks one of them starts another. After one of this account's own, whose bundle went along
// (State_storeOwnLists), the server is asked what it has.
State_e2eeProtocolError :: proc(state: ^State, serverID: int) {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 {
		return
	}
	selfUserID := State_selfUserID(state, serverID)
	uploadedOwn := selfUserID > 0 && state.e2ee[index].listUploadUserID == selfUserID
	state.e2ee[index].listUploadUserID = 0
	if uploadedOwn {
		state.e2ee[index].published = false
		state.e2ee[index].ownListsDiffer = true
		user := ServerE2EEState_user(&state.e2ee[index], selfUserID)
		user.wanted = true
		user.fetching = true // it counts as failed with the others, so there is a pause first
	}
	for user in state.e2ee[index].users {
		if user.fetching || user.digestFetching || user.listsFetching {
			State_e2eeKeyRequestsFailed(state, &state.e2ee[index])
			return
		}
	}
}

// After an answer was applied: the pause and the count of failures end once nothing is wanted
// any more. An answer during a pause (it was on its way when something else was refused) shows
// that the server works.
State_e2eeKeysAnswered :: proc(state: ^State, e2ee: ^ServerE2EEState) {
	nowMS := State_e2eeNowMS(state)
	inFlight, wanted := false, false
	for user in e2ee.users {
		inFlight ||= user.fetching || user.digestFetching || user.listsFetching
		wanted ||= user.wanted || user.digestWanted || user.listsWanted
	}
	e2ee.keysWaitingSinceMS = inFlight ? nowMS : 0
	if !wanted {
		e2ee.keyRetry = {}
		return
	}
	E2EERetry_sooner(&e2ee.keyRetry, nowMS, rand.float64())
}

// The user waits for a key now, or the server has shown that it works: the next try for its bundles
// and digests comes sooner.
State_e2eeRetrySooner :: proc(state: ^State, serverID: int) {
	if index := State_e2eeServerIndex(state^, serverID); index >= 0 {
		E2EERetry_sooner(&state.e2ee[index].keyRetry, State_e2eeNowMS(state), rand.float64())
	}
}

// The server sent the user list, which it reads from its database (#276: every session gets one
// once a lost connection is back): the next try of everything on that server comes sooner.
State_e2eeRetryAllSooner :: proc(state: ^State, serverID: int) {
	State_e2eeRetrySooner(state, serverID)
	nowMS := State_e2eeNowMS(state)
	for &logs in state.roomLogs {
		if logs.serverID != serverID {
			continue
		}
		for &room in logs.rooms {
			E2EERetry_sooner(&room.fetchRetry, nowMS, rand.float64())
		}
	}
	for &chains in state.roomChains {
		if chains.serverID != serverID {
			continue
		}
		for &room in chains.rooms {
			E2EERetry_sooner(&room.setupRetry, nowMS, rand.float64())
		}
	}
}

// Whether a wanted bundle waits for the digest instead: the pin's ML-KEM key is still in memory
// from the last session, so the digest alone can say that it may be used.
@(private = "file")
ServerE2EEState_waitsForDigest :: proc(e2ee: ^ServerE2EEState, user: E2EEUser) -> bool {
	if !user.digestFetching || user.status != .Unknown {
		return false
	}
	pin, hasPin := KeyStore_pin(&e2ee.store, user.userID)
	return hasPin && KeyPin_sealingKeysLoaded(pin)
}

// Sends the requests for what is wanted and not on its way yet, unless a pause holds them back:
// bundles first, then the digests of the other accounts (a bundle says more than its digest), then
// device lists.
// Returns how many bundles were asked for.
State_e2eeSendWantedKeys :: proc(state: ^State, serverID: int, forceBundle := false) -> int {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	index := State_e2eeServerIndex(state^, serverID)
	if transportIndex < 0 || index < 0 || !State_isServerConnected(state, serverID) {
		return 0
	}
	e2ee := &state.e2ee[index]
	nowMS := State_e2eeNowMS(state)
	if E2EERetry_paused(e2ee.keyRetry, nowMS) {
		return 0
	}
	e2ee.keyRetry.dueMS = 0
	bundles := make([dynamic]int, 0, 8)
	defer delete(bundles)
	digests := make([dynamic]int, 0, 8)
	defer delete(digests)
	for user in e2ee.users {
		if user.wanted {
			if !user.fetching &&
			   (forceBundle || !ServerE2EEState_waitsForDigest(e2ee, user)) {
				append(&bundles, user.userID)
			}
		} else if user.digestWanted && !user.digestFetching {
			append(&digests, user.userID)
		}
	}
	transport := &state.serverTransports[transportIndex]
	requested, bundlesOK := State_e2eeSendKeyRequests(state, e2ee, transport, bundles[:], false)
	if !bundlesOK {
		State_e2eeKeyRequestsFailed(state, e2ee)
		return requested
	}
	State_e2eeSendDigestRequests(state, e2ee, transport, digests[:])
	if !State_e2eeSendDeviceLists(state, e2ee, transport) {
		State_e2eeKeyRequestsFailed(state, e2ee)
	}
	return requested
}

// Asks for the digests of userIDs at sign-in, whether or not a bundle is wanted too.
State_e2eeSendDigestRequests :: proc(
	state: ^State,
	e2ee: ^ServerE2EEState,
	transport: ^ClientServerTransport,
	userIDs: []int,
) {
	if _, ok := State_e2eeSendKeyRequests(state, e2ee, transport, userIDs, true); !ok {
		State_e2eeKeyRequestsFailed(state, e2ee)
	}
}

// Asks for userIDs' bundles, or their digests, in batches of USER_KEYS_FETCH_MAX. ok is false
// when the transport did not take one.
@(private = "file")
State_e2eeSendKeyRequests :: proc(
	state: ^State,
	e2ee: ^ServerE2EEState,
	transport: ^ClientServerTransport,
	userIDs: []int,
	digests: bool,
) -> (
	requested: int,
	ok: bool,
) {
	bridge := digests ? e2eeFetchDigestsBridge : e2eeFetchBridge
	ClientNetworkWorker_lock(state.networkWorker)
	defer ClientNetworkWorker_unlock(state.networkWorker)
	for start := 0; start < len(userIDs); start += common.USER_KEYS_FETCH_MAX {
		batch := userIDs[start:min(start + common.USER_KEYS_FETCH_MAX, len(userIDs))]
		if !bridge(transport, batch) {
			return requested, false
		}
		for userID in batch {
			user := ServerE2EEState_user(e2ee, userID)
			if digests {
				user.digestFetching = true
			} else {
				user.fetching = true
			}
		}
		requested += len(batch)
		e2ee.keysWaitingSinceMS = State_e2eeNowMS(state)
	}
	return requested, true
}

// Periodic work (the frame loop and the harness call it): requests nobody answered fail, and
// what is wanted goes out once its pause has passed. Returns whether the window may have to say
// something else now.
State_e2eeTick :: proc(state: ^State) -> (changed: bool) {
	State_unsavedKeyStoresTick(state)
	State_earlyMessagesSettle(state)
	for index in 0 ..< len(state.e2ee) {
		if state.e2ee[index].deletesDue {
			State_directKeysChanged(state, state.e2ee[index].serverID)
			changed = true
		}
	}
	changed |= State_roomLogsTick(state)
	State_keySealsTick(state)
	for &e2ee in state.e2ee {
		if e2ee.publishRetryMS != 0 &&
		   State_e2eeNowMS(state) >= e2ee.publishRetryMS &&
		   State_isServerConnected(state, e2ee.serverID) {
			e2ee.publishRetryMS = 0
			e2ee.published = false
			State_e2eePublish(state, e2ee.serverID)
		}
		if State_e2eeNowMS(state) >= e2ee.heardDueMS {
			e2ee.heardDueMS = State_e2eeNowMS(state) + KEY_PIN_HEARD_STEP_SECONDS * 1_000
			State_e2eeHeardUntil(state, e2ee.serverID)
		}
		if e2ee.heldKeysDue {
			State_sendHeldKeys(state, e2ee.serverID)
		}
		waiting := false
		for user in e2ee.users {
			waiting ||= user.wanted || user.digestWanted || user.listsWanted
			waiting ||= len(user.serverLacks) > 0
		}
		if !waiting || !State_isServerConnected(state, e2ee.serverID) {
			continue
		}
		nowMS := State_e2eeNowMS(state)
		if e2ee.keysWaitingSinceMS != 0 &&
		   nowMS - e2ee.keysWaitingSinceMS >= E2EE_KEY_ANSWER_TIMEOUT_MS {
			State_e2eeKeyRequestsFailed(state, &e2ee)
			changed = true
		}
		State_e2eeSendWantedKeys(state, e2ee.serverID)
	}
	changed |= State_ownMessagesTick(state)
	return State_ownDevicesTick(state) || changed
}

// What the composer of the direct conversation with a Pending peer says once the key took a few
// tries, or "" before that.
State_directKeyRetryNote :: proc(
	state: ^State,
	serverID, peerUserID: int,
	peerLabel: string,
	allocator := context.temp_allocator,
) -> string {
	index := State_e2eeServerIndex(state^, serverID)
	if index < 0 || state.e2ee[index].keyRetry.failures < E2EE_RETRY_NOTE_AFTER {
		return ""
	}
	queued := false
	if cacheIndex := State_serverDirectCacheIndex(state^, serverID); cacheIndex >= 0 {
		cache := &state.serverDirectCaches[cacheIndex]
		conversationIndex := ServerDirectCache_conversationCacheIndex(cache^, peerUserID)
		queued = conversationIndex >= 0 && len(cache.caches[conversationIndex].queued) > 0
	}
	format := queued ? DIRECT_KEY_RETRY_QUEUED_FORMAT : DIRECT_KEY_RETRY_FORMAT
	return fmt.aprintf(format, common.nameInText(peerLabel), allocator = allocator)
}
