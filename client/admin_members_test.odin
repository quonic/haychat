#+feature dynamic-literals
package client

import "../common"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

// The Members table of Server settings → Admin (#70, admin_members.odin): the search, the role
// and state filters, the pages, live changes under a filter, and the rows that stay for the
// account being acted on.

ADMIN_MEMBERS_TEST_SELF :: 3
ADMIN_MEMBERS_TEST_ADMIN_ROLE :: 1
ADMIN_MEMBERS_TEST_HELPERS :: 5

// "bob,carol": the nicknames of a page.
@(private = "file")
adminMembersTestNames :: proc(users: []^common.UserSummary) -> string {
	names := make([dynamic]string, context.temp_allocator)
	for user in users {
		append(&names, userLabel(user.nickname, user.id))
	}
	return strings.join(names[:], ",", context.temp_allocator)
}

// The names the table of the open screen shows, with "+confirm" on the row of an open
// confirmation and "+roles" on the one with the role picker.
@(private = "file")
adminMembersTestRows :: proc(state: ^State) -> string {
	view := buildServerSettingsView(state).admin
	rows := make([dynamic]string, context.temp_allocator)
	for member in view.members {
		confirm := view.confirm.kind != .None && view.confirm.userID == member.userID
		append(
			&rows,
			fmt.tprintf(
				"%s%s%s",
				member.label,
				confirm ? "+confirm" : "",
				member.rolesOpen ? "+roles" : "",
			),
		)
	}
	return strings.join(rows[:], ",", context.temp_allocator)
}

@(private = "file")
adminMembersTestCount :: proc(state: ^State) -> string {
	return buildServerSettingsView(state).admin.membersView.countLabel
}

@(private = "file")
adminMembersTestSearch :: proc(state: ^State, text: string) {
	filter := &state.serverSettings.memberFilter
	clear(&filter.search)
	append(&filter.search, text)
	State_adminMemberSearchChanged(state)
}

// An admin with Server settings open on a server with the accounts given and the roles admin
// and helpers.
@(private = "file")
adminMembersTestState :: proc(serverID: int, users: ..common.UserSummary) -> State {
	state := testUpdateStateForServer(testRoomAdminServer(serverID))
	testApplyConnectedAs(&state, serverID, ADMIN_MEMBERS_TEST_SELF, true)
	roles := ClientTransportRuntimeEvent {
		kind     = .RoleListReceived,
		serverID = serverID,
	}
	append(
		&roles.roles,
		common.RoleSummary {
			id = ADMIN_MEMBERS_TEST_ADMIN_ROLE,
			name = strings.clone("admin"),
			permissions = common.SERVER_PERMISSIONS_ALL,
			builtin = true,
		},
		common.RoleSummary{id = ADMIN_MEMBERS_TEST_HELPERS, name = strings.clone("helpers")},
	)
	State_applyRuntimeEvent(&state, &roles)
	ClientTransportRuntimeEvent_deinit(&roles)
	testApplyUserList(&state, serverID, ..users)
	assert(State_openServerSettings(&state, serverID), "expected Server settings to open")
	return state
}

// What the server sends every session when an account changes or is new.
@(private = "file")
adminMembersTestUpdated :: proc(state: ^State, serverID: int, user: common.UserSummary) {
	event := ClientTransportRuntimeEvent {
		kind     = .UserUpdated,
		serverID = serverID,
		user     = user,
	}
	event.user.nickname = strings.clone(user.nickname)
	event.user.roleIds = testCloneIDs(user.roleIds[:])
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(test)
testAdminMemberFilterMatches :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	helpers := [dynamic]int{ADMIN_MEMBERS_TEST_HELPERS}
	defer delete(helpers)
	users := [?]common.UserSummary {
		{id = 9, nickname = "Bob"},
		{id = 11, nickname = "carol", isAdmin = true},
		{id = 12, nickname = "Émile", isBanned = true, roleIds = helpers},
		{id = 14},
		{id = 13, nickname = "bobby", isBanned = true},
	}
	admins := common.RoleSummary{id = ADMIN_MEMBERS_TEST_ADMIN_ROLE, builtin = true}
	helperRole := common.RoleSummary{id = ADMIN_MEMBERS_TEST_HELPERS}
	expectNames :: proc(
		t: ^testing.T,
		users: []common.UserSummary,
		search: string,
		role: ^common.RoleSummary,
		banned: AdminMemberStateFilter,
		expected: string,
		what: string,
	) {
		filter := AdminMemberFilter {
			banned = banned,
		}
		defer AdminMemberFilter_deinit(&filter)
		append(&filter.search, search)
		page := buildAdminMemberPage(users, filter, role, nil)
		testExpectString(t, adminMembersTestNames(page.users), expected, what)
		testing.expect_value(t, page.matches, len(page.users))
	}
	expectNames(t, users[:], "", nil, .Any, "User 14,Bob,bobby,carol,Émile", "everyone, by name")
	expectNames(t, users[:], "BOB", nil, .Any, "Bob,bobby", "either case")
	expectNames(t, users[:], "  aro ", nil, .Any, "carol", "inside a name, trimmed")
	// Other characters compare exactly, as the names sort (lessFolded).
	expectNames(t, users[:], "Émi", nil, .Any, "Émile", "a non-ASCII name")
	expectNames(t, users[:], "émi", nil, .Any, "", "no folding outside ASCII")
	expectNames(t, users[:], "É", nil, .Any, "Émile", "one non-ASCII letter")
	expectNames(t, users[:], "user 1", nil, .Any, "User 14", "the label of an unnamed account")
	expectNames(t, users[:], "nobody", nil, .Any, "", "no match")
	expectNames(t, users[:], "", &admins, .Any, "carol", "admins")
	expectNames(t, users[:], "", &helperRole, .Any, "Émile", "holders of a role")
	expectNames(t, users[:], "", nil, .Banned, "bobby,Émile", "banned accounts")
	expectNames(t, users[:], "", nil, .NotBanned, "User 14,Bob,carol", "the others")
	expectNames(t, users[:], "b", nil, .NotBanned, "Bob", "filters together")
	expectNames(t, users[:], "", &admins, .Banned, "", "filters that leave nobody")
}

@(test)
testAdminMemberPages :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	users := make([]common.UserSummary, 2 * ADMIN_MEMBERS_PAGE_SIZE + 5, context.temp_allocator)
	for &user, index in users {
		// Listed in reverse, so the table's order is its own.
		id := len(users) - index
		user = {id = id, nickname = fmt.tprintf("user-%03d", id)}
	}
	last := len(users)

	page := buildAdminMemberPage(users, {}, nil, nil)
	testing.expect_value(t, page.pageCount, 3)
	testing.expect_value(t, page.matches, last)
	testing.expect_value(t, len(page.users), ADMIN_MEMBERS_PAGE_SIZE)
	testing.expect_value(t, page.users[0].id, 1)
	page = buildAdminMemberPage(users, {page = 1}, nil, nil)
	testing.expect_value(t, page.users[0].id, ADMIN_MEMBERS_PAGE_SIZE + 1)
	page = buildAdminMemberPage(users, {page = 2}, nil, nil)
	testing.expect_value(t, len(page.users), 5)
	testing.expect_value(t, page.users[4].id, last)

	// A page past the end (the list shrank) is the last one, a negative one the first.
	page = buildAdminMemberPage(users, {page = 9}, nil, nil)
	testing.expect_value(t, page.page, 2)
	page = buildAdminMemberPage(users, {page = -1}, nil, nil)
	testing.expect_value(t, page.page, 0)
	// Exactly one full page needs no second one, and nobody at all is one empty page.
	page = buildAdminMemberPage(users[:ADMIN_MEMBERS_PAGE_SIZE], {}, nil, nil)
	testing.expect_value(t, page.pageCount, 1)
	page = buildAdminMemberPage(nil, {page = 1}, nil, nil)
	testing.expect(
		t,
		page.pageCount == 1 && page.page == 0 && len(page.users) == 0,
		fmt.tprintf("expected one empty page, got %v", page),
	)

	// An account kept for an open action comes first when its own page is not shown, once when
	// it is, and is not counted as a match when the filter leaves it out.
	page = buildAdminMemberPage(users, {}, nil, {last})
	testing.expect(
		t,
		len(page.users) == ADMIN_MEMBERS_PAGE_SIZE + 1 &&
		page.users[0].id == last &&
		page.users[1].id == 1,
		"expected the kept account before the page",
	)
	page = buildAdminMemberPage(users, {page = 2}, nil, {last})
	testing.expect_value(t, len(page.users), 5)
	page = buildAdminMemberPage(users, {banned = .Banned}, nil, {7})
	testing.expect(
		t,
		page.matches == 0 && len(page.users) == 1 && page.users[0].id == 7,
		"expected only the kept account",
	)
	page = buildAdminMemberPage(users, {}, nil, {999})
	testing.expect_value(t, len(page.users), ADMIN_MEMBERS_PAGE_SIZE)
}

// Renames, roles, bans and new accounts arrive under a filter: the table follows them and the
// filter stays.
@(test)
testAdminMemberFilterFollowsLiveChanges :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	helpers := [dynamic]int{ADMIN_MEMBERS_TEST_HELPERS}
	defer delete(helpers)
	state := adminMembersTestState(
		1151,
		{id = ADMIN_MEMBERS_TEST_SELF, nickname = "alice", isAdmin = true},
		{id = 9, nickname = "bob", roleIds = helpers},
		{id = 11, nickname = "carol", isAdmin = true},
		{id = 12, nickname = "dave", isBanned = true},
	)
	defer State_deinit(&state)
	testExpectString(t, adminMembersTestRows(&state), "alice (you),bob,carol,dave", "everyone")
	testExpectString(t, adminMembersTestCount(&state), "4 of 4 accounts", "the count")
	view := buildServerSettingsView(&state).admin.membersView
	testing.expect(t, !view.filtered && view.pageCount == 1, "expected no filter and no pager")

	adminMembersTestSearch(&state, "bo")
	testExpectString(t, adminMembersTestRows(&state), "bob", "the search")
	testExpectString(t, adminMembersTestCount(&state), "1 of 4 accounts", "one match")
	adminMembersTestUpdated(&state, 1151, {id = 12, nickname = "Bodo", isBanned = true})
	adminMembersTestUpdated(&state, 1151, {id = 20, nickname = "abbot"})
	testExpectString(t, adminMembersTestRows(&state), "abbot,bob,Bodo", "a rename and a new one")
	testExpectString(t, adminMembersTestCount(&state), "3 of 5 accounts", "the new total")
	adminMembersTestUpdated(&state, 1151, {id = 9, nickname = "robert"})
	testExpectString(t, adminMembersTestRows(&state), "abbot,Bodo", "a rename out of the search")

	State_clearAdminMemberFilter(&state)
	State_setAdminMemberRoleFilter(&state, ADMIN_MEMBERS_TEST_HELPERS)
	testExpectString(t, adminMembersTestRows(&state), "", "the rename took bob's roles")
	view = buildServerSettingsView(&state).admin.membersView
	testExpectString(t, view.emptyNote, "No account matches.", "the note")
	adminMembersTestUpdated(&state, 1151, {id = 20, nickname = "abbot", roleIds = helpers})
	testExpectString(t, adminMembersTestRows(&state), "abbot", "a new holder of the role")
	// The role is deleted: nothing is left to filter by.
	State_roleDeleted(&state, 1151, ADMIN_MEMBERS_TEST_HELPERS)
	testExpectString(t, adminMembersTestCount(&state), "5 of 5 accounts", "a deleted role")

	State_setAdminMemberRoleFilter(&state, ADMIN_MEMBERS_TEST_ADMIN_ROLE)
	testExpectString(t, adminMembersTestRows(&state), "alice (you),carol", "the admins")
	State_clearAdminMemberFilter(&state)
	State_setAdminMemberStateFilter(&state, .Banned)
	testExpectString(t, adminMembersTestRows(&state), "Bodo", "the banned")
	adminMembersTestUpdated(&state, 1151, {id = 9, nickname = "robert", isBanned = true})
	testExpectString(t, adminMembersTestRows(&state), "Bodo,robert", "a ban")

	// Another visit starts with everyone.
	State_closeServerSettings(&state)
	State_openServerSettings(&state, 1151)
	testExpectString(t, adminMembersTestCount(&state), "5 of 5 accounts", "a new visit")
}

// Whatever the filter and the page say, the account an action is open for or was used on stays
// listed, so its confirmation, its answer and the pointer stay on it.
@(test)
testAdminMemberActionKeepsItsRow :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	sync.mutex_lock(&adminSendBridgeTestMutex)
	defer sync.mutex_unlock(&adminSendBridgeTestMutex)
	testAdminUseStub()
	defer testAdminRestore()
	state := adminMembersTestState(
		1152,
		{id = ADMIN_MEMBERS_TEST_SELF, nickname = "alice", isAdmin = true},
		{id = 9, nickname = "bob"},
		{id = 11, nickname = "carol", isAdmin = true},
		{id = 12, nickname = "dave", isBanned = true},
	)
	defer State_deinit(&state)

	// The confirmation opened for bob stays his through a rename and out of the search.
	adminMembersTestSearch(&state, "bo")
	State_openAdminConfirm(&state, 1152, .Kick, 9)
	adminMembersTestUpdated(&state, 1152, {id = 9, nickname = "robert"})
	adminMembersTestUpdated(&state, 1152, {id = 20, nickname = "bodo"})
	testExpectString(t, adminMembersTestRows(&state), "bodo,robert+confirm", "renamed away")
	testExpectString(t, adminMembersTestCount(&state), "1 of 5 accounts", "it is no match")
	adminMembersTestSearch(&state, "carol")
	testExpectString(t, adminMembersTestRows(&state), "carol,robert+confirm", "another search")
	State_submitAdminConfirm(&state)
	testing.expect_value(t, adminSendBridgeTestLast.userID, 9)

	// Sent: a new search is about something else.
	adminMembersTestSearch(&state, "carol")
	testExpectString(t, adminMembersTestRows(&state), "carol", "the confirmation is gone")

	// "Remove admin" takes carol out of the Admins filter; her row stays, with the answer.
	State_clearAdminMemberFilter(&state)
	State_setAdminMemberRoleFilter(&state, ADMIN_MEMBERS_TEST_ADMIN_ROLE)
	State_adminSetRole(&state, 1152, 11, false)
	adminMembersTestUpdated(&state, 1152, {id = 11, nickname = "carol"})
	testExpectString(t, adminMembersTestRows(&state), "alice (you),carol", "the row stays")
	testExpectString(t, adminMembersTestCount(&state), "1 of 5 accounts", "but does not match")
	State_setAdminMemberRoleFilter(&state, ADMIN_MEMBERS_TEST_ADMIN_ROLE)
	testExpectString(t, adminMembersTestRows(&state), "alice (you)", "until the filter is used")

	// The same for an unban, and for the role picker.
	State_clearAdminMemberFilter(&state)
	State_setAdminMemberStateFilter(&state, .Banned)
	State_adminUnban(&state, 1152, 12)
	adminMembersTestUpdated(&state, 1152, {id = 12, nickname = "dave"})
	testExpectString(t, adminMembersTestRows(&state), "dave", "the unbanned account stays")
	testExpectString(
		t,
		buildServerSettingsView(&state).admin.membersView.emptyNote,
		"",
		"no note beside a row",
	)
	State_openMemberRoles(&state, 1152, 12)
	State_setAdminMemberStateFilter(&state, .Banned)
	testExpectString(t, adminMembersTestRows(&state), "dave+roles", "the open picker")
}

// Opening an action from a menu shows an account that is on a later page, and a page change
// lets go of the one used last.
@(test)
testAdminMemberActionFromAnotherPage :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	users := make([dynamic]common.UserSummary, context.temp_allocator)
	append(
		&users,
		common.UserSummary{id = ADMIN_MEMBERS_TEST_SELF, nickname = "alice", isAdmin = true},
	)
	for index in 0 ..< ADMIN_MEMBERS_PAGE_SIZE + 3 {
		append(
			&users,
			common.UserSummary{id = 100 + index, nickname = fmt.tprintf("member-%02d", index)},
		)
	}
	state := adminMembersTestState(1153, ..users[:])
	defer State_deinit(&state)
	target := 100 + ADMIN_MEMBERS_PAGE_SIZE + 2

	view := buildServerSettingsView(&state).admin
	testing.expect_value(t, len(view.members), ADMIN_MEMBERS_PAGE_SIZE)
	testExpectString(t, view.membersView.pageLabel, "Page 1 of 2", "the page")
	State_openAdminConfirm(&state, 1153, .Ban, target)
	view = buildServerSettingsView(&state).admin
	testing.expect(
		t,
		len(view.members) == ADMIN_MEMBERS_PAGE_SIZE + 1 && view.members[0].userID == target,
		"expected the account of the confirmation first",
	)

	State_setAdminMemberPage(&state, 1)
	testing.expect(
		t,
		state.serverSettings.memberFilter.scrollToTop,
		"expected the view asked to show the page's first row",
	)
	view = buildServerSettingsView(&state).admin
	testing.expect_value(t, len(view.members), 4)
	State_cancelAdminConfirm(&state)
	State_setAdminMemberPage(&state, 0)
	view = buildServerSettingsView(&state).admin
	testing.expect_value(t, len(view.members), ADMIN_MEMBERS_PAGE_SIZE)
	testing.expect_value(t, view.members[0].userID, ADMIN_MEMBERS_TEST_SELF)
	// Another search or filter starts at its first page, also when it has a second one.
	for change in ([?]proc(state: ^State) {
			proc(state: ^State) {adminMembersTestSearch(state, "member")},
			proc(state: ^State) {State_setAdminMemberStateFilter(state, .NotBanned)},
			proc(state: ^State) {State_setAdminMemberRoleFilter(state, 0)},
			State_clearAdminMemberFilter,
		}) {
		State_setAdminMemberPage(&state, 1)
		change(&state)
		shown := buildServerSettingsView(&state).admin.membersView
		testExpectString(t, shown.pageLabel, "Page 1 of 2", "the page after another filter")
	}
	// Accounts leave the list only with the server's next list, which may leave fewer pages.
	State_setAdminMemberPage(&state, 1)
	testApplyUserList(&state, 1153, ..users[:3])
	view = buildServerSettingsView(&state).admin
	testing.expect_value(t, view.membersView.page, 0)
	testing.expect_value(t, len(view.members), 3)
}
