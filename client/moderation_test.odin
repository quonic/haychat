#+feature dynamic-literals
package client

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"
import "ui"
import SDL "vendor:sdl3"
import "vendor:sdl3/ttf"

// The moderation log and the bans on the client (protocol 47, #113, moderation.odin): decoding,
// paging, when they are asked for and dropped, what the rows say, and the harness.

MODERATION_TEST_SERVER :: 1911
MODERATION_TEST_HARNESS_SERVER :: 1912
MODERATION_TEST_SELF :: 3
MODERATION_TEST_BOB :: 9

@(private = "file")
moderationTestSends: [ModerationSend]int
@(private = "file")
moderationTestBefore: int
@(private = "file")
moderationTestFilter: common.ModerationLogFilter
// How many of the next requests cannot be sent.
@(private = "file")
moderationTestUnsent: int

// Every test that opens Server settings as an admin asks for the log through the bridge, without
// holding the mutex, so only the requests of this file's servers count.
@(private = "file")
moderationTestStub :: proc(
	transport: ^ClientServerTransport,
	send: ModerationSend,
	beforeID: int,
	filter: common.ModerationLogFilter,
) -> bool {
	if transport.serverID != MODERATION_TEST_SERVER &&
	   transport.serverID != MODERATION_TEST_HARNESS_SERVER {
		return ClientServerTransport_sendModerationRequest(transport, send, beforeID, filter)
	}
	if moderationTestUnsent > 0 {
		moderationTestUnsent -= 1
		return false
	}
	moderationTestSends[send] += 1
	moderationTestBefore = beforeID
	// Only the log's: the bans, asked for right after it when the screen opens, have none.
	if send == .Log {
		moderationTestFilter = filter
	}
	return true
}

// Signed in as MODERATION_TEST_SELF with permissions, bob (now "robert") in the directory.
@(private = "file")
moderationTestState :: proc(permissions: common.ServerPermissions, isAdmin: bool) -> State {
	state := testUpdateStateForServer(testRoomAdminServer(MODERATION_TEST_SERVER))
	event := ClientTransportRuntimeEvent {
		kind        = .Connected,
		serverID    = MODERATION_TEST_SERVER,
		userID      = MODERATION_TEST_SELF,
		nickname    = strings.clone("mira"),
		isAdmin     = isAdmin,
		permissions = permissions,
	}
	State_applyRuntimeEvent(&state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	testApplyRoles(
		&state,
		MODERATION_TEST_SERVER,
		{"admin", {}},
		{"mods", {.BanMembers}},
		{"helpers", {}},
	)
	testApplyUserList(
		&state,
		MODERATION_TEST_SERVER,
		{
			id = MODERATION_TEST_SELF,
			nickname = "mira",
			isAdmin = isAdmin,
			roleIds = testRoleIDs(isAdmin ? 1 : 2),
		},
		{id = MODERATION_TEST_BOB, nickname = "robert", isBanned = true},
	)
	return state
}

// Decodes payload as the worker does and applies the event. Returns its kind.
@(private = "file")
moderationTestReceive :: proc(
	state: ^State,
	messageType: common.MessageType,
	payload: any,
) -> ClientTransportRuntimeEventKind {
	transport := testAdminTransport(MODERATION_TEST_SERVER)
	defer ClientServerTransport_deinit(&transport)
	event := testAdminTranslate(&transport, messageType, payload)
	defer ClientTransportRuntimeEvent_deinit(&event)
	kind := event.kind
	State_applyRuntimeEvent(state, &event)
	return kind
}

@(private = "file")
moderationTestEntries :: proc(ids: ..int) -> [dynamic]common.ModerationLogEntry {
	entries := make([dynamic]common.ModerationLogEntry, 0, len(ids), context.temp_allocator)
	for id in ids {
		append(
			&entries,
			common.ModerationLogEntry {
				id = id,
				action = .Kick,
				createdAt = "2026-12-24 10:00:00+00",
				actorUserId = MODERATION_TEST_SELF,
				actorName = "mira",
				targetUserId = MODERATION_TEST_BOB,
				targetName = "bob",
			},
		)
	}
	return entries
}

@(private = "file")
moderationTestIDs :: proc(state: ^State) -> string {
	ids := make([dynamic]string, 0, context.temp_allocator)
	for row in buildModerationLogView(state, MODERATION_TEST_SERVER).rows {
		append(&ids, fmt.tprintf("%d", row.id))
	}
	return strings.join(ids[:], ",", context.temp_allocator)
}

@(test)
testModerationLogPagesAndRights :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&adminSendBridgeTestMutex)
	defer sync.mutex_unlock(&adminSendBridgeTestMutex)
	moderationTestSends = {}
	moderationSendBridge = moderationTestStub
	defer moderationSendBridge = ClientServerTransport_sendModerationRequest
	state := moderationTestState({}, true)
	defer State_deinit(&state)

	testing.expect(
		t,
		State_openServerSettings(&state, MODERATION_TEST_SERVER) &&
		moderationTestSends == [ModerationSend]int{.Log = 1, .Bans = 1},
		"expected an admin's Server settings to ask for the log and the bans",
	)
	Page :: common.ServerAdminModerationLogPayload
	testing.expect(
		t,
		moderationTestReceive(
			&state,
			.ServerAdminModerationLog,
			Page{entries = moderationTestEntries(9, 8, 7), hasMore = true},
		) == .ModerationLogReceived,
		"expected the page to decode",
	)
	testExpectString(t, moderationTestIDs(&state), "9,8,7", "the newest page")
	_ = State_requestMoreModerationLog(&state, MODERATION_TEST_SERVER)
	testing.expect(t, moderationTestBefore == 7, "expected older entries than the oldest held")
	view := buildModerationLogView(&state, MODERATION_TEST_SERVER)
	testing.expect(t, view.pending && view.hasMore, "expected to wait for the next page")
	// A page that starts with an entry held already adds only the older ones.
	_ = moderationTestReceive(
		&state,
		.ServerAdminModerationLog,
		Page{beforeId = 8, entries = moderationTestEntries(7, 5)},
	)
	testExpectString(t, moderationTestIDs(&state), "9,8,7,5", "the pages joined")
	view = buildModerationLogView(&state, MODERATION_TEST_SERVER)
	testing.expect(t, !view.pending && !view.hasMore, "expected the end of the log")

	// Pages a server never sends: out of order, and not older than the cursor.
	for page in ([?]Page {
			{entries = moderationTestEntries(3, 4)},
			{beforeId = 5, entries = moderationTestEntries(5)},
			{entries = moderationTestEntries(0)},
		}) {
		testing.expectf(
			t,
			moderationTestReceive(&state, .ServerAdminModerationLog, page) == .ProtocolError ||
			moderationTestIDs(&state) == "9,8,7,5",
			"expected %v refused",
			page,
		)
	}

	// What this admin does is asked for again, since it is in the log now.
	result := ClientTransportRuntimeEvent {
		kind        = .AdminActionResult,
		serverID    = MODERATION_TEST_SERVER,
		adminAction = .Kick,
		peerUserID  = MODERATION_TEST_BOB,
		message     = strings.clone("Kicked robert"),
	}
	State_applyRuntimeEvent(&state, &result)
	ClientTransportRuntimeEvent_deinit(&result)
	testing.expect(
		t,
		moderationTestSends[.Log] == 3 && moderationTestBefore == 0,
		"expected the newest page again after one's own action",
	)

	// The admin role goes: the log goes with it, and an answer on its way is not kept.
	account := ClientTransportRuntimeEvent {
		kind        = .AccountUpdated,
		serverID    = MODERATION_TEST_SERVER,
		permissions = {.BanMembers},
	}
	State_applyRuntimeEvent(&state, &account)
	_ = moderationTestReceive(
		&state,
		.ServerAdminModerationLog,
		Page{entries = moderationTestEntries(9)},
	)
	view = buildModerationLogView(&state, MODERATION_TEST_SERVER)
	testing.expect(
		t,
		!view.loaded && len(view.rows) == 0,
		"expected no log without the admin role",
	)
}

// One person's part of the log (#303): found with the search, asked for with the filter, and
// never mixed with what was held or is on its way.
@(test)
testModerationLogOfOnePerson :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&adminSendBridgeTestMutex)
	defer sync.mutex_unlock(&adminSendBridgeTestMutex)
	moderationTestSends = {}
	moderationSendBridge = moderationTestStub
	defer moderationSendBridge = ClientServerTransport_sendModerationRequest
	state := moderationTestState({}, true)
	defer State_deinit(&state)
	_ = State_openServerSettings(&state, MODERATION_TEST_SERVER)
	Page :: common.ServerAdminModerationLogPayload
	ABOUT_BOB :: common.ModerationLogFilter{targetUserId = MODERATION_TEST_BOB}
	BY_BOB :: common.ModerationLogFilter{actorUserId = MODERATION_TEST_BOB}
	_ = moderationTestReceive(
		&state,
		.ServerAdminModerationLog,
		Page{entries = moderationTestEntries(9, 8), hasMore = true},
	)
	// The people found, and the note about them.
	found :: proc(state: ^State, search: string) -> string {
		clear(&state.serverSettings.moderationSearch)
		append(&state.serverSettings.moderationSearch, search)
		view := buildModerationLogView(state, MODERATION_TEST_SERVER)
		names := make([dynamic]string, 0, context.temp_allocator)
		for person in view.people {
			append(&names, fmt.tprintf("%d %s", person.id, person.label))
		}
		append(&names, view.peopleNote)
		return strings.join(names[:], "|", context.temp_allocator)
	}
	testExpectString(t, found(&state, ""), "", "nobody without a search")
	testExpectString(t, found(&state, "  "), "", "nobody for spaces")
	testExpectString(t, found(&state, "ROB"), "9 robert|", "a part of the name in either case")
	testExpectString(t, found(&state, "r"), "3 mira|9 robert|", "both, by name")
	testExpectString(t, found(&state, "zoe"), "No account matches.", "nobody of that name")

	click :: proc(state: ^State, action: ModerationLogAction) -> string {
		return runModerationLogAction(state, MODERATION_TEST_SERVER, action)
	}
	pick := ModerationLogAction{kind = .ShowPerson, userID = MODERATION_TEST_BOB}
	testExpectString(t, click(&state, pick), "", "robert picked")
	view := buildModerationLogView(&state, MODERATION_TEST_SERVER)
	testing.expect(
		t,
		moderationTestFilter == ABOUT_BOB &&
		moderationTestBefore == 0 &&
		view.pending &&
		!view.loaded &&
		len(view.rows) == 0 &&
		len(view.people) == 0 &&
		view.personID == MODERATION_TEST_BOB &&
		view.sides[int(ModerationLogSide.About)].checked &&
		!view.sides[int(ModerationLogSide.By)].checked &&
		len(state.serverSettings.moderationSearch) == 0,
		"expected what was done to robert asked for, and nothing else shown",
	)
	testExpectString(t, view.filterText, "Only what was done to robert.", "whose entries")
	testExpectString(t, view.emptyNote, "Nothing was done to robert.", "without any")

	// The page asked for before the choice comes late, and does not end the wait either.
	_ = moderationTestReceive(
		&state,
		.ServerAdminModerationLog,
		Page{entries = moderationTestEntries(10)},
	)
	view = buildModerationLogView(&state, MODERATION_TEST_SERVER)
	testing.expect(t, view.pending && !view.loaded, "expected everybody's page dropped")
	_ = moderationTestReceive(
		&state,
		.ServerAdminModerationLog,
		Page{filter = ABOUT_BOB, entries = moderationTestEntries(7, 5), hasMore = true},
	)
	testExpectString(t, moderationTestIDs(&state), "7,5", "robert's entries")
	// Load more, Refresh and one's own action stay with him.
	testExpectString(t, click(&state, {kind = .LoadMore}), "", "Load more")
	testing.expect(
		t,
		moderationTestFilter == ABOUT_BOB && moderationTestBefore == 5,
		"expected robert's older entries",
	)
	testExpectString(t, click(&state, {kind = .Refresh}), "", "Refresh")
	testing.expect(
		t,
		moderationTestFilter == ABOUT_BOB && moderationTestBefore == 0,
		"expected robert's newest entries",
	)
	State_moderationActionApplied(&state, MODERATION_TEST_SERVER)
	testing.expect(
		t,
		moderationTestFilter == ABOUT_BOB && moderationTestSends[.Log] == 5,
		"expected robert's entries after one's own action",
	)
	// An entry that is not his does not come from a server that keeps to the filter.
	testing.expect(
		t,
		moderationTestReceive(
			&state,
			.ServerAdminModerationLog,
			Page{filter = BY_BOB, entries = moderationTestEntries(4)},
		) != .ModerationLogReceived,
		"expected another's entry refused",
	)

	pick.side = .By
	_ = click(&state, pick)
	view = buildModerationLogView(&state, MODERATION_TEST_SERVER)
	testing.expect(
		t,
		moderationTestFilter == BY_BOB &&
		!view.loaded &&
		view.sides[int(ModerationLogSide.By)].checked &&
		!view.sides[int(ModerationLogSide.About)].checked,
		"expected what robert did asked for",
	)
	testExpectString(t, view.filterText, "Only what was done by robert.", "what he did")

	// A refusal ends the wait, so that Refresh works again.
	State_transportProtocolError(&state, MODERATION_TEST_SERVER, "The database is not available")
	view = buildModerationLogView(&state, MODERATION_TEST_SERVER)
	testing.expect(t, !view.pending && !view.loaded, "expected nothing waited for")

	_ = click(&state, {kind = .ShowEverybody})
	view = buildModerationLogView(&state, MODERATION_TEST_SERVER)
	testing.expect(
		t,
		moderationTestFilter == {} && view.personID == 0 && view.pending,
		"expected everybody's entries asked for",
	)
	testExpectString(t, view.emptyNote, "Nothing has been done yet.", "an empty log")

	// The screen opened again, and an admin role lost and given back, start with everybody.
	_ = click(&state, pick)
	_ = State_openServerSettings(&state, MODERATION_TEST_SERVER)
	testing.expect(t, moderationTestFilter == {}, "expected everybody on a screen opened again")
	_ = click(&state, pick)
	for isAdmin in ([?]bool{false, true}) {
		account := ClientTransportRuntimeEvent {
			kind     = .AccountUpdated,
			serverID = MODERATION_TEST_SERVER,
			isAdmin  = isAdmin,
		}
		State_applyRuntimeEvent(&state, &account)
	}
	view = buildModerationLogView(&state, MODERATION_TEST_SERVER)
	testing.expect(t, view.personID == 0 && !view.loaded, "expected no person kept")
}

@(test)
testBansFollowTheRightAndTheDirectory :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&adminSendBridgeTestMutex)
	defer sync.mutex_unlock(&adminSendBridgeTestMutex)
	moderationTestSends = {}
	moderationSendBridge = moderationTestStub
	defer moderationSendBridge = ClientServerTransport_sendModerationRequest
	state := moderationTestState({.KickMembers}, false)
	defer State_deinit(&state)

	account :: proc(state: ^State, permissions: common.ServerPermissions) {
		event := ClientTransportRuntimeEvent {
			kind        = .AccountUpdated,
			serverID    = MODERATION_TEST_SERVER,
			permissions = permissions,
		}
		State_applyRuntimeEvent(state, &event)
	}
	userUpdated :: proc(state: ^State, isBanned: bool) {
		event := ClientTransportRuntimeEvent {
			kind     = .UserUpdated,
			serverID = MODERATION_TEST_SERVER,
			user     = {
				id = MODERATION_TEST_BOB,
				nickname = strings.clone("robert"),
				isBanned = isBanned,
			},
		}
		State_applyRuntimeEvent(state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	bans :: proc(state: ^State, bans: ..common.AdminBan) {
		payload: common.ServerAdminBansPayload
		payload.bans = make([dynamic]common.AdminBan, 0, len(bans), context.temp_allocator)
		append(&payload.bans, ..bans)
		_ = moderationTestReceive(state, .ServerAdminBans, payload)
	}
	note :: proc(state: ^State) -> string {
		for member in buildServerSettingsView(state).admin.members {
			if member.userID == MODERATION_TEST_BOB {
				return member.banNote
			}
		}
		return "no row"
	}

	_ = State_openServerSettings(&state, MODERATION_TEST_SERVER)
	testing.expect(t, moderationTestSends == {}, "expected nothing asked without the rights")
	testExpectString(t, note(&state), "", "no reason without BanMembers")

	account(&state, {.BanMembers})
	testing.expect(
		t,
		moderationTestSends == [ModerationSend]int{.Bans = 1, .Log = 0},
		"expected the bans, and not the log, once BanMembers was given",
	)
	bans(
		&state,
		{
			userId = MODERATION_TEST_BOB,
			reason = "spam",
			bannedAt = "2026-12-24 10:00:00+00",
			bannedByUserId = MODERATION_TEST_SELF,
			bannedByName = "myra",
		},
	)
	testExpectString(
		t,
		note(&state),
		"Banned 2026-12-24 10:00 UTC by myra (now mira): spam",
		"a ban with who set it, by the name they had",
	)
	// Made in SQL, before the log: nobody to name, and no reason.
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	bans(&state, {userId = MODERATION_TEST_BOB, bannedAt = "2026-12-24 10:00:00+00"})
	testExpectString(
		t,
		note(&state),
		"Banned 2026-12-24 10:00 UTC, without a reason",
		"a ban without a name or reason",
	)

	// Unbanned and banned again before the answer is there: asked once more, after it.
	moderationTestSends = {}
	userUpdated(&state, false)
	testing.expect(t, moderationTestSends[.Bans] == 1, "expected the bans after an unban")
	userUpdated(&state, true)
	testing.expect(t, moderationTestSends[.Bans] == 1, "expected one request at a time")
	bans(&state)
	testing.expect(t, moderationTestSends[.Bans] == 2, "expected the bans again")
	bans(&state)
	userUpdated(&state, true)
	testing.expect(t, moderationTestSends[.Bans] == 2, "expected no request without a change")

	// The permission goes, and the reasons with it, also those on their way.
	SPAM :: common.AdminBan {
		userId = MODERATION_TEST_BOB,
		reason = "spam",
	}
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	bans(&state, SPAM)
	testExpectString(t, note(&state), "Banned: spam", "the reason of the new ban")
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	account(&state, {.KickMembers})
	testExpectString(t, note(&state), "", "no reason once BanMembers went")
	bans(&state, SPAM)
	testExpectString(t, note(&state), "", "no reason from a late answer")
	// Given back while an answer is still due: asked for afresh.
	account(&state, {.BanMembers})
	account(&state, {.KickMembers})
	moderationTestSends = {}
	account(&state, {.BanMembers})
	testing.expect(t, moderationTestSends[.Bans] == 1, "expected the bans with the right back")

	// The connection is lost, with that request on its way, and comes back with Server settings
	// open: asked for again. Without the permission, which went meanwhile, what was held goes.
	reconnect :: proc(state: ^State, permissions: common.ServerPermissions) {
		for kind in ([?]ClientTransportRuntimeEventKind{.Disconnected, .Connected}) {
			event := ClientTransportRuntimeEvent {
				kind        = kind,
				serverID    = MODERATION_TEST_SERVER,
				userID      = MODERATION_TEST_SELF,
				nickname    = strings.clone("mira"),
				permissions = permissions,
			}
			State_applyRuntimeEvent(state, &event)
			ClientTransportRuntimeEvent_deinit(&event)
		}
	}
	moderationTestSends = {}
	reconnect(&state, {.BanMembers})
	testing.expect(t, moderationTestSends[.Bans] == 1, "expected the bans after a reconnect")
	bans(&state, SPAM)
	testExpectString(t, note(&state), "Banned: spam", "the reason after a reconnect")
	reconnect(&state, {.KickMembers})
	testing.expect(t, moderationTestSends[.Bans] == 1, "expected no request without the right")
	testExpectString(t, note(&state), "", "no reason once BanMembers went while it was away")
}

// Delivers a page of bans of these accounts, all for one reason. Returns the event's kind.
@(private = "file")
moderationTestBansPage :: proc(
	state: ^State,
	beforeID: int,
	hasMore: bool,
	reason: string,
	userIDs: ..int,
) -> ClientTransportRuntimeEventKind {
	payload := common.ServerAdminBansPayload {
		beforeId = beforeID,
		hasMore  = hasMore,
	}
	payload.bans = make([dynamic]common.AdminBan, 0, len(userIDs), context.temp_allocator)
	for userID in userIDs {
		append(&payload.bans, common.AdminBan{userId = userID, reason = reason})
	}
	return moderationTestReceive(state, .ServerAdminBans, payload)
}

// The bans held, as "90a,80b": the account and the reason.
@(private = "file")
moderationTestBansHeld :: proc(state: ^State) -> string {
	bans := make([dynamic]string, 0, context.temp_allocator)
	for ban in State_serverConnection(state, MODERATION_TEST_SERVER).adminBans {
		append(&bans, fmt.tprintf("%d%s", ban.userId, ban.reason))
	}
	return strings.join(bans[:], ",", context.temp_allocator)
}

// Expects count requests for bans so far, the last one for the page before beforeID.
@(private = "file")
moderationTestBansAsked :: proc(t: ^testing.T, count, beforeID: int, what: string) {
	testing.expectf(
		t,
		moderationTestSends[.Bans] == count && moderationTestBefore == beforeID,
		"%s: expected request %d before %d, got %d before %d",
		what,
		count,
		beforeID,
		moderationTestSends[.Bans],
		moderationTestBefore,
	)
}

// The bans come in pages (#303), each asked for after the one before, and a page replaces only
// what it covers.
@(test)
testBansArriveInPages :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&adminSendBridgeTestMutex)
	defer sync.mutex_unlock(&adminSendBridgeTestMutex)
	moderationTestSends = {}
	moderationSendBridge = moderationTestStub
	defer moderationSendBridge = ClientServerTransport_sendModerationRequest
	state := moderationTestState({.BanMembers}, false)
	defer State_deinit(&state)

	_ = State_openServerSettings(&state, MODERATION_TEST_SERVER)
	moderationTestBansAsked(t, 1, 0, "the first page")
	_ = moderationTestBansPage(&state, 0, true, "a", 90, 80)
	moderationTestBansAsked(t, 2, 80, "the page after it")
	_ = moderationTestBansPage(&state, 80, true, "a", 70, 60)
	moderationTestBansAsked(t, 3, 60, "the one after that")
	_ = moderationTestBansPage(&state, 60, false, "a", 50)
	moderationTestBansAsked(t, 3, 60, "nothing after the last")
	testExpectString(t, moderationTestBansHeld(&state), "90a,80a,70a,60a,50a", "every page")

	// Asked again: what a page covers is replaced, and the rest stays until its page is there.
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	moderationTestBansAsked(t, 4, 0, "the first page again")
	_ = moderationTestBansPage(&state, 0, true, "b", 95, 80)
	testExpectString(
		t,
		moderationTestBansHeld(&state),
		"95b,80b,70a,60a,50a",
		"90 unbanned, 95 banned",
	)
	// A ban meanwhile waits for the last page.
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	moderationTestBansAsked(t, 5, 80, "one page at a time")
	_ = moderationTestBansPage(&state, 80, true, "b", 65, 60)
	testExpectString(
		t,
		moderationTestBansHeld(&state),
		"95b,80b,65b,60b,50a",
		"70 unbanned, 65 banned",
	)
	moderationTestBansAsked(t, 6, 60, "the last page")
	_ = moderationTestBansPage(&state, 60, false, "b")
	testExpectString(t, moderationTestBansHeld(&state), "95b,80b,65b,60b", "50 unbanned")
	moderationTestBansAsked(t, 7, 0, "the ban that was made meanwhile")

	// A refusal stops it, and the next request starts from the first page.
	State_transportProtocolError(&state, MODERATION_TEST_SERVER, "The database is not available")
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	moderationTestBansAsked(t, 8, 0, "a request after a refusal")
	_ = moderationTestBansPage(&state, 0, false, "c")
	testExpectString(t, moderationTestBansHeld(&state), "", "nobody banned any more")

	// Pages a server never sends: out of order, not below the cursor, and more after nothing.
	testing.expect(
		t,
		moderationTestBansPage(&state, 0, false, "d", 50, 60) != .AdminBansReceived &&
		moderationTestBansPage(&state, 50, false, "d", 50) != .AdminBansReceived &&
		moderationTestBansPage(&state, 0, true, "d") != .AdminBansReceived &&
		moderationTestBansPage(&state, -1, false, "d") != .AdminBansReceived &&
		moderationTestBansPage(&state, 0, false, "d", 0) != .AdminBansReceived,
		"expected the pages refused",
	)
	testExpectString(t, moderationTestBansHeld(&state), "", "nothing of them kept")
}

// Only the page asked for last is taken (#303): the server decides neither how much this client
// asks for nor how much it holds.
@(test)
testBansPagesNobodyAskedFor :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&adminSendBridgeTestMutex)
	defer sync.mutex_unlock(&adminSendBridgeTestMutex)
	moderationTestSends = {}
	moderationSendBridge = moderationTestStub
	defer moderationSendBridge = ClientServerTransport_sendModerationRequest
	state := moderationTestState({.BanMembers}, false)
	defer State_deinit(&state)

	_ = moderationTestBansPage(&state, 0, true, "a", 90)
	testExpectString(t, moderationTestBansHeld(&state), "", "a page without a request")
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	_ = moderationTestBansPage(&state, 50, true, "a", 40)
	testExpectString(t, moderationTestBansHeld(&state), "", "a page after the first")
	moderationTestBansAsked(t, 1, 0, "nothing after it")
	_ = moderationTestBansPage(&state, 0, true, "a", 90, 80)
	moderationTestBansAsked(t, 2, 80, "the page after the first")
	_ = moderationTestBansPage(&state, 0, true, "b", 95, 70)
	_ = moderationTestBansPage(&state, 90, true, "b", 85, 75)
	testExpectString(t, moderationTestBansHeld(&state), "90a,80a", "pages that came before")
	moderationTestBansAsked(t, 2, 80, "nothing after them")
	_ = moderationTestBansPage(&state, 80, false, "a", 60)
	_ = moderationTestBansPage(&state, 80, true, "b", 70)
	_ = moderationTestBansPage(&state, 0, true, "b", 95)
	testExpectString(t, moderationTestBansHeld(&state), "90a,80a,60a", "pages after the last")
	moderationTestBansAsked(t, 2, 80, "nothing after the last")
}

// A server whose pages never end (one ban each here) is asked ADMIN_BANS_PAGES_MAX times, the
// bans beyond are not held, and the Members table says that some are missing.
@(test)
testBansStopAfterAFixedNumberOfPages :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&adminSendBridgeTestMutex)
	defer sync.mutex_unlock(&adminSendBridgeTestMutex)
	moderationTestSends = {}
	moderationSendBridge = moderationTestStub
	defer moderationSendBridge = ClientServerTransport_sendModerationRequest
	state := moderationTestState({.BanMembers}, false)
	defer State_deinit(&state)
	note :: proc(state: ^State) -> string {
		return buildServerSettingsView(state).admin.membersView.bansCutNote
	}

	_ = State_openServerSettings(&state, MODERATION_TEST_SERVER)
	_ = moderationTestBansPage(&state, 0, false, "a", 1000, 7, 6)
	testExpectString(t, note(&state), "", "no note while every ban is held")

	moderationTestSends = {}
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	// A ban made meanwhile asks once more after the last page of this run, not without end.
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	for run in 0 ..< 2 {
		for page in 0 ..< 100 {
			beforeID := page == 0 ? 0 : 1000 - page + 1
			_ = moderationTestBansPage(&state, beforeID, true, "b", 1000 - page)
			if page == ADMIN_BANS_PAGES_MAX - 2 {
				testing.expect(
					t,
					run == 1 || strings.has_suffix(moderationTestBansHeld(&state), "b,7a,6a"),
					"expected the bans of the pages to come still held",
				)
			}
			if page == ADMIN_BANS_PAGES_MAX - 1 {
				break
			}
		}
		asked := (run + 1) * ADMIN_BANS_PAGES_MAX + (run == 0 ? 1 : 0)
		testing.expectf(
			t,
			moderationTestSends[.Bans] == asked,
			"run %d: expected %d requests, got %d",
			run,
			asked,
			moderationTestSends[.Bans],
		)
		testing.expect(
			t,
			len(State_serverConnection(&state, MODERATION_TEST_SERVER).adminBans) ==
			ADMIN_BANS_PAGES_MAX,
			"expected only the bans of these pages held",
		)
		testExpectString(
			t,
			note(&state),
			"This server has more bans than HayChat loads (20). Older banned accounts are " +
			"listed without the date, the name and the reason.",
			"the note that the list is cut",
		)
	}
	_ = moderationTestBansPage(&state, 1000 - ADMIN_BANS_PAGES_MAX + 1, true, "b", 900)
	testing.expect(
		t,
		moderationTestSends[.Bans] == 2 * ADMIN_BANS_PAGES_MAX,
		"expected no request for a page beyond",
	)

	// The note goes with the last page of a run that ends, and with the right to see the bans.
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	_ = moderationTestBansPage(&state, 0, true, "c", 1000)
	testing.expect(t, len(note(&state)) > 0, "expected the note while the pages are coming")
	_ = moderationTestBansPage(&state, 1000, false, "c", 7)
	testExpectString(t, moderationTestBansHeld(&state), "1000c,7c", "every ban again")
	testExpectString(t, note(&state), "", "no note once every ban is held")
	State_serverConnection(&state, MODERATION_TEST_SERVER).adminBansCut = true
	event := ClientTransportRuntimeEvent {
		kind        = .AccountUpdated,
		serverID    = MODERATION_TEST_SERVER,
		permissions = {.KickMembers},
	}
	State_applyRuntimeEvent(&state, &event)
	testExpectString(t, note(&state), "", "no note without BanMembers")
}

// The note that the bans are cut stands above the accounts of the Members table.
@(test)
testBansCutNoteIsDrawn :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := moderationTestState({.BanMembers}, false)
	defer State_deinit(&state)
	state.serverSettings.open = true
	state.serverSettings.serverID = MODERATION_TEST_SERVER

	assert(ttf.Init(), "expected SDL_ttf")
	defer ttf.Quit()
	// High enough to show the table without scrolling.
	surface := SDL.CreateSurface(1000, 3000, .RGBA32)
	defer SDL.DestroySurface(surface)
	renderer := SDL.CreateSoftwareRenderer(surface)
	assert(renderer != nil, "expected a software renderer")
	defer SDL.DestroyRenderer(renderer)
	ctx: ui.Context
	fonts := ui.FontData{FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}
	assert(ui.init(&ctx, nil, renderer, fonts), "expected the UI context")
	defer ui.destroy(&ctx)
	ui.enableAutomation(&ctx)

	for cut in ([]bool{false, true}) {
		State_serverConnection(&state, MODERATION_TEST_SERVER).adminBansCut = cut
		// The second frame knows the height of the first one's content.
		for _ in 0 ..< 2 {
			banner: ConnectionBanner
			ui.beginFrame(&ctx)
			viewServerSettings(&state, &ctx, {0, 0, 1000, 3000}, &banner)
			ui.endFrame(&ctx)
		}
		// Where the count, the note and an account's button are drawn, from the top.
		tops := [3]f32{-1, -1, -1}
		for drawn in ctx.automation.texts {
			text := ui.Automation_text(ctx.automation, drawn)
			for part, index in ([?]string{"2 of 2 accounts", "has more bans than", "Unban"}) {
				if tops[index] < 0 && strings.contains(text, part) {
					tops[index] = drawn.rect.y
				}
			}
		}
		testing.expectf(
			t,
			tops[0] > 0 &&
			tops[2] > tops[0] &&
			(cut ? tops[1] > tops[0] && tops[1] < tops[2] : tops[1] < 0),
			"cut %v: expected the note between the count and the accounts, got %v",
			cut,
			tops,
		)
	}
}

// A refusal does not say what was refused (#303). The bans may be asked for again after it, which
// ends the run before instead of going on beside it.
@(test)
testBansAfterARefusal :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&adminSendBridgeTestMutex)
	defer sync.mutex_unlock(&adminSendBridgeTestMutex)
	moderationTestSends = {}
	moderationSendBridge = moderationTestStub
	defer moderationSendBridge = ClientServerTransport_sendModerationRequest
	state := moderationTestState({.BanMembers}, false)
	defer State_deinit(&state)
	refuse :: proc(state: ^State) {
		State_transportProtocolError(state, MODERATION_TEST_SERVER, "Role not found")
	}

	// Something else was refused, and nobody asked again: the run goes on.
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	refuse(&state)
	_ = moderationTestBansPage(&state, 0, true, "a", 90, 80)
	moderationTestBansAsked(t, 2, 80, "the second page after a refusal")
	refuse(&state)
	// Asked again: the answer to the run before is dropped, and only the new run goes on.
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	moderationTestBansAsked(t, 3, 0, "the first page again")
	_ = moderationTestBansPage(&state, 80, true, "a", 70, 60)
	testExpectString(t, moderationTestBansHeld(&state), "90a,80a", "the older run's page")
	moderationTestBansAsked(t, 3, 0, "nothing after the older run's page")
	_ = moderationTestBansPage(&state, 0, true, "b", 90, 80)
	moderationTestBansAsked(t, 4, 80, "the new run's second page")
	_ = moderationTestBansPage(&state, 80, false, "b", 70)
	testExpectString(t, moderationTestBansHeld(&state), "90b,80b,70b", "the new run's bans")
	moderationTestBansAsked(t, 4, 80, "nothing after the new run")

	// Both runs wait for a first page, and their answers look the same. The older one may lack
	// the ban that was made in between, so the bans are asked for once more after it.
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	refuse(&state)
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	moderationTestBansAsked(t, 6, 0, "a second first page")
	_ = moderationTestBansPage(&state, 0, false, "c", 90)
	moderationTestBansAsked(t, 7, 0, "the bans once more")
	_ = moderationTestBansPage(&state, 0, false, "d", 90, 85)
	testExpectString(t, moderationTestBansHeld(&state), "90d,85d", "the ban made in between")
	_ = moderationTestBansPage(&state, 0, false, "d", 90, 85)
	moderationTestBansAsked(t, 7, 0, "nothing after that")
}

// A page that cannot be asked for ends the run (#303). The bans held stay, and the next request
// starts from the first page: at once when one was waiting for the end of the run.
@(test)
testBansPageThatCannotBeAskedFor :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&adminSendBridgeTestMutex)
	defer sync.mutex_unlock(&adminSendBridgeTestMutex)
	moderationTestSends = {}
	moderationTestUnsent = 0
	defer moderationTestUnsent = 0
	moderationSendBridge = moderationTestStub
	defer moderationSendBridge = ClientServerTransport_sendModerationRequest
	state := moderationTestState({.BanMembers}, false)
	defer State_deinit(&state)

	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	_ = moderationTestBansPage(&state, 0, false, "a", 90, 80, 70)
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	moderationTestUnsent = 1
	_ = moderationTestBansPage(&state, 0, true, "b", 90, 80)
	moderationTestBansAsked(t, 2, 0, "no second page")
	testExpectString(t, moderationTestBansHeld(&state), "90b,80b,70a", "the bans held")
	_ = moderationTestBansPage(&state, 80, false, "c", 75)
	testExpectString(t, moderationTestBansHeld(&state), "90b,80b,70a", "a page not asked for")
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	moderationTestBansAsked(t, 3, 0, "the first page again")

	// Bob was banned meanwhile.
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	moderationTestUnsent = 1
	_ = moderationTestBansPage(&state, 0, true, "d", 90, 80)
	moderationTestBansAsked(t, 4, 0, "the bans for the one made meanwhile")
	_ = moderationTestBansPage(&state, 0, false, "e", 90, MODERATION_TEST_BOB)
	testExpectString(t, moderationTestBansHeld(&state), "90e,9e", "every ban")
	moderationTestBansAsked(t, 4, 0, "nothing after them")

	// The first page cannot be asked for either: nothing is waited for.
	moderationTestUnsent = 1
	testExpectString(
		t,
		State_requestAdminBans(&state, MODERATION_TEST_SERVER),
		"Failed to ask for the bans",
		"the error",
	)
	_ = State_requestAdminBans(&state, MODERATION_TEST_SERVER)
	moderationTestBansAsked(t, 5, 0, "a request after one that was not sent")
}

@(test)
testModerationLogRowsSayWhatHappened :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := moderationTestState({}, true)
	defer State_deinit(&state)
	Case :: struct {
		entry:    common.ModerationLogEntry,
		expected: string, // The sentence, then the lines, with "|" between them
	}
	MOD :: 12
	for testCase in ([?]Case {
			{{action = .GrantAdmin}, "vera made bob (now robert) an admin"},
			{
				{action = .RevokeAdmin, permissionsBefore = common.SERVER_PERMISSIONS_ALL},
				"vera took the admin role from bob (now robert)",
			},
			{
				{action = .Rename, newName = "robert", nameLocked = true},
				"vera renamed bob to robert|The name is locked.",
			},
			{
				{action = .Rename, newName = "rob"},
				"vera renamed bob (now robert) to rob|The name is not locked.",
			},
			{
				{action = .Rename, nameLocked = true, targetName = "robert"},
				"vera locked the name of robert",
			},
			{{action = .Rename, targetName = "robert"}, "vera unlocked the name of robert"},
			{{action = .Kick, targetName = "robert"}, "vera kicked robert"},
			{
				{action = .Ban, targetName = "robert", reason = "spam, again"},
				"vera banned robert|Reason: spam, again",
			},
			{
				{action = .Unban, targetName = "robert", reason = "appealed"},
				"vera unbanned robert|Reason: appealed",
			},
			{{action = .Restrict, targetName = "robert"}, "vera restricted robert"},
			{
				{action = .Unrestrict, targetName = "robert"},
				"vera lifted the restriction on robert",
			},
			{
				{
					action = .CreateRole,
					roleName = "helpers",
					permissionsAfter = {.KickMembers, .ManageMessages},
				},
				"vera created the role helpers|Permissions: Kick people, Manage messages",
			},
			{
				{
					action = .EditRole,
					roleName = "helpers",
					newName = "aides",
					permissionsBefore = {.KickMembers, .ManageMessages},
					permissionsAfter = {.BanMembers, .ManageMessages},
				},
				"vera edited the role helpers|New name: aides|Permissions added: Ban people|" +
				"Permissions removed: Kick people",
			},
			{
				{action = .DeleteRole, roleName = "helpers"},
				"vera deleted the role helpers|Permissions: No permissions",
			},
			{
				{action = .MoveRole, roleName = "helpers", placeBefore = 3, placeAfter = 1},
				"vera moved the role helpers from place 3 to place 1",
			},
			{
				{
					action = .SetRoles,
					targetName = "robert",
					rolesAdded = "helpers, mods",
					rolesRemoved = "guests",
					permissionsAfter = {.KickMembers},
				},
				"vera changed the roles of robert|Given: helpers, mods|Taken away: guests|" +
				"Permissions added: Kick people",
			},
			{
				{
					action = .InviteRoles,
					targetName = "robert",
					rolesAdded = "helpers, mods",
					permissionsAfter = {.KickMembers},
				},
				"vera gave robert roles with an invite code|Given: helpers, mods|" +
				"Permissions added: Kick people",
			},
			{
				{
					action = .Ban,
					targetName = "robert",
					reason = "spam",
					roomsFailed = "vault, den",
				},
				"vera banned robert|Reason: spam|" +
				"Encrypted rooms that still listed them: vault, den|" +
				"Ban them again to take them out of these rooms.",
			},
			// Who: an operator in SQL, this account, and an account without a name.
			{
				{action = .Kick, actorUserId = -1, targetName = "robert"},
				"An operator kicked robert",
			},
			{
				{action = .Kick, actorUserId = MODERATION_TEST_SELF, targetName = "robert"},
				"You kicked robert",
			},
			{
				{action = common.ModerationAction(200)},
				"vera did something this version of HayChat cannot show",
			},
		}) {
		entry := testCase.entry
		entry.id = 1
		entry.createdAt = "2026-12-24 10:00:00+00"
		switch entry.actorUserId {
		case -1:
			entry.actorUserId = 0
		case 0:
			entry.actorUserId, entry.actorName = MOD, "vera"
		}
		if int(entry.action) <= int(common.ModerationAction.Unrestrict) ||
		   entry.action == .SetRoles ||
		   entry.action == .InviteRoles {
			entry.targetUserId = MODERATION_TEST_BOB
			if len(entry.targetName) == 0 {
				entry.targetName = "bob"
			}
		}
		payload: common.ServerAdminModerationLogPayload
		payload.entries = make([dynamic]common.ModerationLogEntry, 0, 1, context.temp_allocator)
		append(&payload.entries, entry)
		_ = moderationTestReceive(&state, .ServerAdminModerationLog, payload)
		rows := buildModerationLogView(&state, MODERATION_TEST_SERVER).rows
		assert(len(rows) == 1, "expected one row")
		lines := make([dynamic]string, 0, context.temp_allocator)
		append(&lines, rows[0].title)
		append(&lines, ..rows[0].details)
		testExpectString(
			t,
			strings.join(lines[:], "|", context.temp_allocator),
			testCase.expected,
			fmt.tprintf("%v", testCase.entry.action),
		)
		testExpectString(t, rows[0].time, "2026-12-24 10:00 UTC", "the time")
	}
}

@(test)
testHeadlessRankAndModerationCommands :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&adminSendBridgeTestMutex)
	defer sync.mutex_unlock(&adminSendBridgeTestMutex)
	testAdminUseStub()
	defer testAdminRestore()
	moderationTestSends = {}
	moderationSendBridge = moderationTestStub
	defer moderationSendBridge = ClientServerTransport_sendModerationRequest

	builder := strings.builder_make()
	harness := testHeadlessHarness(&builder, MODERATION_TEST_HARNESS_SERVER)
	defer testHeadlessHarnessDeinit(&harness, &builder)
	testApplyConnectedAs(&harness.state, MODERATION_TEST_HARNESS_SERVER, 3, true)
	testApplyRoles(
		&harness.state,
		MODERATION_TEST_HARNESS_SERVER,
		{"admin", {}},
		{"mods", {}},
		{"helpers", {}},
	)

	Command :: struct {
		line, output: string,
	}
	MODERATION_LOG_USAGE ::
		`{"ok":false,"cmd":"moderation-log","error":"usage: moderation-log [BEFORE_ID] ` +
		`[about=USER_ID] [by=USER_ID]"}`
	for command in ([?]Command {
			{
				"roles-move 3 1",
				`{"ok":true,"cmd":"roles-move","serverID":1912,"roleID":3,"userID":0}`,
			},
			{
				"roles-move 3 top",
				`{"ok":true,"cmd":"roles-move","serverID":1912,"roleID":3,"userID":0}`,
			},
			{
				"roles-move 3 bottom",
				`{"ok":false,"cmd":"roles-move","error":"usage: roles-move ROLE_ID ` +
				`BELOW_ROLE_ID|top"}`,
			},
			{
				"roles-save 0 kick-members,ban-members,rename-members,manage-roles watch",
				`{"ok":true,"cmd":"roles-save","serverID":1912,"roleID":0,"userID":0}`,
			},
			{"moderation-log", `{"ok":true,"cmd":"moderation-log","serverID":1912}`},
			{"moderation-log 40", `{"ok":true,"cmd":"moderation-log","serverID":1912}`},
			{
				"moderation-log 40 about=9 by=3",
				`{"ok":true,"cmd":"moderation-log","serverID":1912}`,
			},
			{"moderation-log by=3", `{"ok":true,"cmd":"moderation-log","serverID":1912}`},
			{"moderation-log soon", MODERATION_LOG_USAGE},
			{"moderation-log -1", MODERATION_LOG_USAGE},
			{"moderation-log about=0", MODERATION_LOG_USAGE},
			{"moderation-log by=mira", MODERATION_LOG_USAGE},
			{"moderation-log about=9 40", MODERATION_LOG_USAGE},
			{"admin-bans", `{"ok":true,"cmd":"admin-bans","serverID":1912}`},
		}) {
		headlessHandleLine(&harness, command.line)
		testExpectString(
			t,
			testHeadlessTakeOutput(&builder),
			fmt.tprintf("%s\n", command.output),
			command.line,
		)
		if command.line == "roles-move 3 top" {
			testing.expect(
				t,
				adminSendBridgeTestLast ==
				AdminRequest{action = .MoveRole, roleID = 3, belowRoleID = 1},
				"expected the top to be below admin",
			)
		}
		if command.line == "moderation-log 40 about=9 by=3" {
			testing.expect(
				t,
				moderationTestBefore == 40 &&
				moderationTestFilter ==
					common.ModerationLogFilter{targetUserId = 9, actorUserId = 3},
				"expected the page before 40 of what mira did to robert",
			)
		}
	}
	testing.expect(
		t,
		adminSendBridgeTestLast.permissions ==
		common.ServerPermissions{.KickMembers, .BanMembers, .RenameMembers, .ManageRoles} &&
		moderationTestSends == [ModerationSend]int{.Log = 4, .Bans = 1} &&
		moderationTestBefore == 0,
		"expected the new permissions by name and both lists asked for",
	)

	log := ClientTransportRuntimeEvent {
		kind          = .ModerationLogReceived,
		serverID      = MODERATION_TEST_HARNESS_SERVER,
		moderationLog = {
			beforeId = 40,
			filter = {targetUserId = 9, actorUserId = 3},
			hasMore = true,
		},
	}
	append(
		&log.moderationLog.entries,
		common.ModerationLogEntry {
			id = 39,
			action = .EditRole,
			createdAt = strings.clone("2026-12-24 10:00:00+00"),
			actorUserId = 3,
			actorName = strings.clone("mira"),
			roleId = 2,
			roleName = strings.clone("mods"),
			permissionsAfter = {.BanMembers},
			roomsFailed = strings.clone("vault, den"),
		},
	)
	defer ClientTransportRuntimeEvent_deinit(&log)
	line, kind, ok := headlessRenderRuntimeEvent(&log)
	defer delete(line)
	testing.expect(t, ok && kind == .ModerationLog, "expected a moderation_log event")
	testExpectString(
		t,
		line,
		`{"event":"moderation_log","serverID":1912,"beforeID":40,"aboutID":9,"byID":3,` +
		`"hasMore":true,"entries":[` +
		`{"id":39,"action":"edit-role","createdAt":"2026-12-24 10:00:00+00","actorID":3,` +
		`"actorName":"mira","targetID":0,"targetName":"","roleID":2,"roleName":"mods",` +
		`"newName":"","nameLocked":false,"reason":"","permissionsBefore":[],` +
		`"permissionsAfter":["ban-members"],"rolesAdded":"","rolesRemoved":"",` +
		`"placeBefore":0,"placeAfter":0,"roomsFailed":"vault, den"}]}`,
		"the moderation_log line",
	)
	bans := ClientTransportRuntimeEvent {
		kind     = .AdminBansReceived,
		serverID = MODERATION_TEST_HARNESS_SERVER,
		adminBans = {beforeId = 12},
	}
	append(
		&bans.adminBans.bans,
		common.AdminBan {
			userId = 9,
			reason = strings.clone("spam"),
			bannedAt = strings.clone("2026-12-24 10:00:00+00"),
			bannedByUserId = 3,
			bannedByName = strings.clone("mira"),
		},
	)
	defer ClientTransportRuntimeEvent_deinit(&bans)
	bansLine, bansKind, bansOK := headlessRenderRuntimeEvent(&bans)
	defer delete(bansLine)
	testing.expect(t, bansOK && bansKind == .AdminBans, "expected an admin_bans event")
	testExpectString(
		t,
		bansLine,
		`{"event":"admin_bans","serverID":1912,"beforeID":12,"hasMore":false,` +
		`"bans":[{"userID":9,` +
		`"reason":"spam","bannedAt":"2026-12-24 10:00:00+00","bannedByID":3,` +
		`"bannedByName":"mira"}]}`,
		"the admin_bans line",
	)
}

// Both requests as the server decodes them.
@(test)
testModerationRequestsReachTheServer :: proc(t: ^testing.T) {
	server := testRoomAdminServer(1913)
	config := testConfigWithServers({server})
	defer Config_deinit(&config)
	transport, serverTransport, ok := buildEstablishedTransportPair(server, config)
	assert(ok, "expected transport pair setup to succeed")
	defer ClientServerTransport_deinit(&transport)
	packetBytes, built := ClientServerTransport_buildEncryptedPacketBytes(
		&transport,
		.ClientAdminListModerationLog,
		common.ClientAdminListModerationLogPayload{beforeId = 40, filter = {actorUserId = 9}},
	)
	assert(built, "expected the request packet to build")
	defer delete(packetBytes)
	outer: common.Packet
	assert(cbor.unmarshal(packetBytes, &outer) == nil, "expected the outer packet to decode")
	defer delete(outer.payload)
	inner, openOK := common.openPacketForSession(&serverTransport, outer)
	assert(openOK, "expected the server to open the packet")
	defer delete(inner.payload)
	request: common.ClientAdminListModerationLogPayload
	testing.expect(
		t,
		inner.messageType == .ClientAdminListModerationLog &&
		cbor.unmarshal(inner.payload, &request) == nil &&
		request.beforeId == 40 &&
		request.filter == common.ModerationLogFilter{actorUserId = 9},
		"expected the cursor and the filter to arrive",
	)
	// Without a live session both report it.
	offline := testAdminTransport(1914)
	defer ClientServerTransport_deinit(&offline)
	for send in ModerationSend {
		testing.expect(
			t,
			!ClientServerTransport_sendModerationRequest(&offline, send, 0, {}) &&
			offline.lastError == NOT_CONNECTED_MESSAGE,
			"expected no request without a live session",
		)
	}
}
