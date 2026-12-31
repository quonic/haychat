package client

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"

// Rank on the client (protocol 47, #113, role_rank.odin): which controls a role other than admin
// gets, by permission and rank, in the Members table, the context menus, the Roles list and
// form and the member role picker, live; and the order of the roles.

RANK_TEST_SERVER :: 1901
RANK_TEST_SELF :: 3 // mods and helpers
RANK_TEST_ADMIN :: 5
RANK_TEST_SENIOR :: 6 // guests and seniors
RANK_TEST_EQUAL :: 7 // mods and guests
RANK_TEST_LOWER :: 8 // helpers
RANK_TEST_PLAIN :: 9 // No role
RANK_TEST_BANNED :: 10 // No role, banned

TestRole :: struct {
	name:        string,
	permissions: common.ServerPermissions,
}

// Replaces the server's role list, highest rank first: the IDs are 1, 2, 3 … and the first role
// is the built-in one.
testApplyRoles :: proc(state: ^State, serverID: int, roles: ..TestRole) {
	event := ClientTransportRuntimeEvent {
		kind     = .RoleListReceived,
		serverID = serverID,
	}
	for role, index in roles {
		append(
			&event.roles,
			common.RoleSummary {
				id = index + 1,
				name = strings.clone(role.name),
				permissions = index == 0 ? common.SERVER_PERMISSIONS_ALL : role.permissions,
				builtin = index == 0,
				position = index,
			},
		)
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// Role IDs in the temp allocator, for testApplyUserList, which copies them.
testRoleIDs :: proc(ids: ..int) -> [dynamic]int {
	list := make([dynamic]int, 0, len(ids), context.temp_allocator)
	append(&list, ..ids)
	return list
}

// Signed in as RANK_TEST_SELF, who holds mods and helpers and through them permissions. The
// order: admin 1, seniors 2, mods 3, helpers 4, guests 5.
@(private = "file")
rankTestState :: proc(permissions: common.ServerPermissions, isAdmin := false) -> State {
	state := testUpdateStateForServer(testRoomAdminServer(RANK_TEST_SERVER))
	event := ClientTransportRuntimeEvent {
		kind        = .Connected,
		serverID    = RANK_TEST_SERVER,
		userID      = RANK_TEST_SELF,
		nickname    = strings.clone(state.config.display_name),
		isAdmin     = isAdmin,
		permissions = permissions,
	}
	State_applyRuntimeEvent(&state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	testApplyNamedRooms(&state, RANK_TEST_SERVER, {id = 1, name = "general"})
	rankTestApplyRoles(&state)
	rankTestApplyUsers(&state, testRoleIDs(3, 4), isAdmin)
	return state
}

@(private = "file")
rankTestApplyRoles :: proc(state: ^State) {
	testApplyRoles(
		state,
		RANK_TEST_SERVER,
		{"admin", {}},
		{"seniors", {.ManageRooms}},
		{"mods", {.KickMembers}},
		{"helpers", {.KickMembers}},
		{"guests", {.CreateInvites}},
	)
}

@(private = "file")
rankTestApplyUsers :: proc(state: ^State, selfRoles: [dynamic]int, isAdmin := false) {
	testApplyUserList(
		state,
		RANK_TEST_SERVER,
		{
			id = RANK_TEST_SELF,
			nickname = "self",
			isOnline = true,
			isAdmin = isAdmin,
			roleIds = selfRoles,
		},
		{id = RANK_TEST_ADMIN, nickname = "boss", isAdmin = true, roleIds = testRoleIDs(1)},
		{id = RANK_TEST_SENIOR, nickname = "senior", roleIds = testRoleIDs(5, 2)},
		{id = RANK_TEST_EQUAL, nickname = "equal", roleIds = testRoleIDs(3, 5)},
		{id = RANK_TEST_LOWER, nickname = "lower", roleIds = testRoleIDs(4)},
		{id = RANK_TEST_PLAIN, nickname = "plain"},
		{id = RANK_TEST_BANNED, nickname = "gone", isBanned = true},
	)
}

@(private = "file")
rankTestPermissions :: proc(state: ^State, permissions: common.ServerPermissions) {
	event := ClientTransportRuntimeEvent {
		kind        = .AccountUpdated,
		serverID    = RANK_TEST_SERVER,
		nickname    = strings.clone("self"),
		permissions = permissions,
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// The controls that are drawn, "label" or "label-" for a disabled one, and "" for none.
@(private = "file")
rankTestControls :: proc(state: ^State, userID: int) -> string {
	controls, known := buildAdminUserControls(state, RANK_TEST_SERVER, userID)
	if !known {
		return "unknown"
	}
	labels := make([dynamic]string, 0, context.temp_allocator)
	for control in ([?]AdminControl {
			controls.rename,
			controls.role,
			controls.kick,
			controls.ban,
			controls.roles,
			controls.restriction,
		}) {
		if control.hidden {
			continue
		}
		// A control that is drawn but cannot be used always says why.
		assert(control.enabled || len(control.reason) > 0, "expected a disabled control to say why")
		append(
			&labels,
			control.enabled ? control.label : fmt.tprintf("%s-", control.label),
		)
	}
	return strings.join(labels[:], ",", context.temp_allocator)
}

// Permission by permission and target by target: the rule of the server's table
// (testRoleHierarchyOnAccountsAgainstPostgreSQL), as the client draws it.
@(test)
testRankDecidesTheAccountControls :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := rankTestState({.KickMembers})
	defer State_deinit(&state)
	Case :: struct {
		permissions: common.ServerPermissions,
		userID:      int,
		expected:    string,
	}
	ALL :: ADMIN_MEMBERS_PERMISSIONS
	REFUSED :: "Rename…-,Kick…-,Ban…-,Roles…-"
	// Whatever the rank says: never oneself.
	oneself := AdminActor{permissions = ALL, isSelf = true, outranks = true}
	testing.expect(t, !AdminActor_may(oneself, .KickMembers), "expected no way to kick oneself")
	for testCase in ([?]Case {
			// Each permission opens its own control and no other.
			{{}, RANK_TEST_PLAIN, ""},
			{{.ManageMessages, .ManageRooms, .ManageRoomMembers}, RANK_TEST_PLAIN, ""},
			{{.KickMembers}, RANK_TEST_PLAIN, "Kick…"},
			{{.BanMembers}, RANK_TEST_PLAIN, "Ban…"},
			{{.BanMembers}, RANK_TEST_BANNED, "Unban"},
			{{.RenameMembers}, RANK_TEST_PLAIN, "Rename…"},
			{{.ManageRoles}, RANK_TEST_PLAIN, "Roles…"},
			// Whoever ranks strictly lower, with or without a role.
			{ALL, RANK_TEST_PLAIN, "Rename…,Kick…,Ban…,Roles…"},
			{ALL, RANK_TEST_LOWER, "Rename…,Kick…,Ban…,Roles…"},
			// Not an equal, not someone whose highest of two roles is higher, not an admin, not
			// oneself.
			{ALL, RANK_TEST_EQUAL, REFUSED},
			{ALL, RANK_TEST_SENIOR, REFUSED},
			{ALL, RANK_TEST_ADMIN, REFUSED},
			{ALL, RANK_TEST_SELF, REFUSED},
			{ALL, 77, "unknown"},
		}) {
		rankTestPermissions(&state, testCase.permissions)
		testExpectString(
			t,
			rankTestControls(&state, testCase.userID),
			testCase.expected,
			fmt.tprintf("%v on user %d", testCase.permissions, testCase.userID),
		)
	}

	// The controls follow the ranks: a role taken away, given, and moved.
	rankTestPermissions(&state, ALL)
	rankTestApplyUsers(&state, testRoleIDs(4))
	testExpectString(t, rankTestControls(&state, RANK_TEST_LOWER), REFUSED, "now an equal")
	rankTestApplyUsers(&state, testRoleIDs(2, 4))
	testExpectString(
		t,
		rankTestControls(&state, RANK_TEST_EQUAL),
		"Rename…,Kick…,Ban…,Roles…",
		"a promoted moderator",
	)
	testExpectString(t, rankTestControls(&state, RANK_TEST_SENIOR), REFUSED, "both are seniors")

	// An account whose role the list does not have yet is out of reach, and one's own unknown
	// roles give no rank.
	rankTestApplyRoles(&state)
	testApplyUserList(
		&state,
		RANK_TEST_SERVER,
		{id = RANK_TEST_SELF, nickname = "self", roleIds = testRoleIDs(3)},
		{id = RANK_TEST_LOWER, nickname = "lower", roleIds = testRoleIDs(99)},
		{id = RANK_TEST_PLAIN, nickname = "plain"},
	)
	testExpectString(t, rankTestControls(&state, RANK_TEST_LOWER), REFUSED, "an unknown role")
	testApplyUserList(
		&state,
		RANK_TEST_SERVER,
		{id = RANK_TEST_SELF, nickname = "self", roleIds = testRoleIDs(99)},
		{id = RANK_TEST_PLAIN, nickname = "plain"},
	)
	testExpectString(t, rankTestControls(&state, RANK_TEST_PLAIN), REFUSED, "no rank of one's own")
}

// The context menu offers the same, and what it opens is gated by the same procedure.
@(test)
testRankDecidesTheMemberMenu :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testHoldLock(t, &adminSendBridgeTestMutex, testAdminRestore)
	testAdminUseStub()
	state := rankTestState({.KickMembers, .BanMembers})
	defer State_deinit(&state)

	menu :: proc(state: ^State, userID: int) -> string {
		State_openContextMenu(state, MemberMenuTarget{RANK_TEST_SERVER, userID}, {10, 10})
		labels := make([dynamic]string, 0, context.temp_allocator)
		for entry in buildContextMenu(state, {}).entries {
			#partial switch entry.action {
			case .AdminRename,
			     .MakeAdmin,
			     .RemoveAdmin,
			     .AdminKick,
			     .AdminBan,
			     .AdminUnban,
			     .MemberRoles:
				append(
					&labels,
					entry.enabled ? entry.label : fmt.tprintf("%s-", entry.label),
				)
			}
		}
		return strings.join(labels[:], ",", context.temp_allocator)
	}
	testExpectString(t, menu(&state, RANK_TEST_LOWER), "Kick…,Ban…", "someone lower")
	testExpectString(t, menu(&state, RANK_TEST_BANNED), "Kick…,Unban", "someone banned")
	testExpectString(t, menu(&state, RANK_TEST_EQUAL), "Kick…-,Ban…-", "an equal")
	testExpectString(t, menu(&state, RANK_TEST_ADMIN), "Kick…-,Ban…-", "an admin")

	_ = menu(&state, RANK_TEST_LOWER)
	_ = State_runContextMenuAction(&state, .AdminBan, {})
	confirm := &state.serverSettings.adminConfirm
	testing.expect(
		t,
		State_serverSettingsVisible(&state) &&
		confirm.kind == .Ban &&
		confirm.userID == RANK_TEST_LOWER,
		"expected Ban… to open the confirmation in Server settings",
	)
	// Nothing opens for whoever the server would refuse, or without the permission.
	testing.expect(
		t,
		!State_openAdminConfirm(&state, RANK_TEST_SERVER, .Kick, RANK_TEST_EQUAL) &&
		!State_openAdminConfirm(&state, RANK_TEST_SERVER, .Ban, RANK_TEST_ADMIN) &&
		!State_openAdminConfirm(&state, RANK_TEST_SERVER, .Ban, RANK_TEST_SELF) &&
		!State_openAdminConfirm(&state, RANK_TEST_SERVER, .Rename, RANK_TEST_LOWER) &&
		!State_openMemberRoles(&state, RANK_TEST_SERVER, RANK_TEST_LOWER) &&
		!State_adminSetRole(&state, RANK_TEST_SERVER, RANK_TEST_LOWER, true),
		"expected what is out of reach not to open",
	)
	testing.expect(t, confirm.kind == .Ban, "expected the open confirmation kept")

	// The permission goes while the confirmation is open: so does the confirmation.
	rankTestPermissions(&state, {.KickMembers})
	testing.expect(t, confirm.kind == .None, "expected the confirmation closed with the permission")
	// And so does the rank.
	testing.expect(t, State_openAdminConfirm(&state, RANK_TEST_SERVER, .Kick, RANK_TEST_LOWER), "")
	rankTestApplyUsers(&state, testRoleIDs(4))
	roles := ClientTransportRuntimeEvent {
		kind     = .UserUpdated,
		serverID = RANK_TEST_SERVER,
		user     = {id = RANK_TEST_SELF, nickname = strings.clone("self")},
	}
	State_applyRuntimeEvent(&state, &roles)
	ClientTransportRuntimeEvent_deinit(&roles)
	testing.expect(t, confirm.kind == .None, "expected it closed with the rank")
	testing.expect(t, adminSendBridgeTestCount == 0, "expected nothing sent")
}

// Protocol 58 (#230): Stop video… in the menu of a video tile, by the rules of the kick, for an
// admin, a moderator and everybody else; and only there.
@(test)
testRankDecidesTheVideoTileMenu :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testHoldLock(t, &adminSendBridgeTestMutex, testAdminRestore)
	testAdminUseStub()
	state := rankTestState({.KickMembers})
	defer State_deinit(&state)
	// In voice, with a stream of everyone and the own one, whose tile is that of a local stream.
	index := State_selectedTransportIndexForServerID(state, RANK_TEST_SERVER)
	transport := &state.serverTransports[index]
	session := new(VideoSession)
	session.transport = transport
	session.serverID = RANK_TEST_SERVER
	session.roomID = 1
	session.selfUserID = RANK_TEST_SELF
	session.allocator = context.allocator
	transport.video = {session = session, roomID = 1, sessionGeneration = 1}
	state.video.session = session
	state.voice.status = .Joined
	state.voice.serverID = RANK_TEST_SERVER
	state.voice.roomID = 1
	state.video.local[.Screen].status = .Starting
	defer {
		state.video.local[.Screen].status = .Off
		state.voice.status = .Idle
		state.voice.serverID = 0
		state.voice.roomID = 0
	}
	testVideoUIStreams(
		&state,
		RANK_TEST_SERVER,
		1,
		{userId = RANK_TEST_ADMIN, kind = .Screen},
		{userId = RANK_TEST_EQUAL, kind = .Screen},
		{userId = RANK_TEST_LOWER, kind = .Screen},
		{userId = RANK_TEST_PLAIN, kind = .Screen},
	)

	open :: proc(state: ^State, userID: int) -> ContextMenuView {
		State_openContextMenu(
			state,
			VideoTileMenuTarget{RANK_TEST_SERVER, 1, userID, .Screen},
			{10, 10},
		)
		return buildContextMenu(state, {})
	}
	stop :: proc(state: ^State, userID: int) -> string {
		view := open(state, userID)
		assert(view.visible, fmt.tprintf("expected a menu on the tile of user %d", userID))
		for entry in view.entries {
			#partial switch entry.action {
			case .AdminStopVideo:
				return entry.enabled ? entry.label : fmt.tprintf("%s-", entry.label)
			case .AdminKick, .AdminBan, .AdminRename, .MemberRoles:
				return "an entry that is not a tile's"
			}
		}
		return ""
	}
	OUTRANKED :: "Stop video (they do not rank below you)-"
	testExpectString(t, stop(&state, RANK_TEST_LOWER), "Stop video…", "someone lower")
	testExpectString(t, stop(&state, RANK_TEST_PLAIN), "Stop video…", "someone without a role")
	testExpectString(t, stop(&state, RANK_TEST_EQUAL), OUTRANKED, "an equal")
	testExpectString(t, stop(&state, RANK_TEST_ADMIN), OUTRANKED, "an admin, for a moderator")
	testExpectString(t, stop(&state, RANK_TEST_SELF), "Stop video (this is yours)-", "oneself")

	// It opens the confirmation, and for nobody out of reach.
	confirm := &state.serverSettings.adminConfirm
	_ = open(&state, RANK_TEST_EQUAL)
	_ = State_runContextMenuAction(&state, .AdminStopVideo, {})
	testing.expect(t, confirm.kind == .None, "expected nothing opened for an equal")
	_ = open(&state, RANK_TEST_LOWER)
	_ = State_runContextMenuAction(&state, .AdminStopVideo, {})
	testing.expect(
		t,
		State_serverSettingsVisible(&state) &&
		confirm.kind == .StopVideo &&
		confirm.userID == RANK_TEST_LOWER &&
		adminSendBridgeTestCount == 0,
		"expected the confirmation in Server settings, and nothing sent yet",
	)

	// Without the permission there is no entry, and an open confirmation closes.
	rankTestPermissions(&state, {.BanMembers, .RenameMembers, .ManageRoles, .ManageMessages})
	testing.expect(t, confirm.kind == .None, "expected the confirmation closed")
	testExpectString(t, stop(&state, RANK_TEST_PLAIN), "", "other permissions")
	rankTestPermissions(&state, {})
	testExpectString(t, stop(&state, RANK_TEST_PLAIN), "", "a plain member")
	testExpectString(t, stop(&state, RANK_TEST_SELF), "", "a plain member's own")

	// The other menus have none.
	rankTestPermissions(&state, {.KickMembers})
	State_openContextMenu(&state, MemberMenuTarget{RANK_TEST_SERVER, RANK_TEST_LOWER}, {10, 10})
	for entry in buildContextMenu(&state, {}).entries {
		testing.expect(t, entry.action != .AdminStopVideo, "expected none in the member menu")
	}
}

// An admin reaches everyone but another admin and themselves.
@(test)
testVideoTileMenuForAnAdmin :: proc(t: ^testing.T) {
	label :: proc(isSelf, isAdmin: bool) -> AdminControl {
		actor := AdminActor {
			isAdmin     = true,
			permissions = common.SERVER_PERMISSIONS_ALL,
			isSelf      = isSelf,
			outranks    = true,
		}
		return adminStopVideoControl(
			adminUserControls(common.UserSummary{id = 9, isAdmin = isAdmin}, actor),
		)
	}
	somebody, admin, oneself := label(false, false), label(false, true), label(true, true)
	testing.expect(t, somebody.enabled && somebody.label == "Stop video…", "somebody")
	testing.expect(
		t,
		!admin.enabled && admin.label == "Stop video (remove their admin role first)",
		"another admin",
	)
	testing.expect(
		t,
		!oneself.enabled && oneself.label == "Stop video (this is yours)",
		"oneself",
	)
}

// A ban needs a reason from everyone but an admin: the field says so, the button waits for one,
// and neither Enter nor invisible characters get past it.
@(test)
testBanAsksForAReason :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testHoldLock(t, &adminSendBridgeTestMutex, testAdminRestore)
	testAdminUseStub()
	{
		state := rankTestState({.KickMembers, .BanMembers})
		defer State_deinit(&state)
		confirm := &state.serverSettings.adminConfirm
		testing.expect(
			t,
			State_openAdminConfirm(&state, RANK_TEST_SERVER, .Ban, RANK_TEST_LOWER),
			"expected the confirmation",
		)
		view := buildServerSettingsView(&state).admin
		testing.expectf(
			t,
			view.confirm.fieldLabel == "Reason (required)" &&
			view.confirm.missing == ADMIN_BAN_REASON_REQUIRED,
			"expected the reason required, got %v",
			view.confirm,
		)
		for blank in ([?]string{"", "   ", "\u200b\u2060 "}) {
			clear(&confirm.text)
			append(&confirm.text, blank)
			testing.expectf(t, !State_submitAdminConfirm(&state), "expected %q refused", blank)
			view = buildServerSettingsView(&state).admin
			testing.expect(
				t,
				adminSendBridgeTestCount == 0 &&
				confirm.kind == .Ban &&
				view.status == ADMIN_BAN_REASON_REQUIRED &&
				len(view.confirm.missing) > 0,
				"expected nothing sent, the confirmation kept and the reason asked for",
			)
		}
		clear(&confirm.text)
		append(&confirm.text, " spam ")
		view = buildServerSettingsView(&state).admin
		testing.expect(t, view.confirm.missing == "", "expected the button ready with a reason")
		testing.expect(t, State_submitAdminConfirm(&state), "expected the ban sent")
		testing.expect(
			t,
			adminSendBridgeTestLast ==
			AdminRequest {
				action = .Ban,
				userID = RANK_TEST_LOWER,
				flag = true,
				reason = "spam",
			},
			fmt.tprintf("expected a ban with its reason, got %v", adminSendBridgeTestLast),
		)
		// A kick needs none.
		_ = State_openAdminConfirm(&state, RANK_TEST_SERVER, .Kick, RANK_TEST_LOWER)
		view = buildServerSettingsView(&state).admin
		testing.expect(
			t,
			view.confirm.fieldLabel == "Reason (optional)" && State_submitAdminConfirm(&state),
			"expected a kick without a reason",
		)
	}
	state := rankTestState({}, isAdmin = true)
	defer State_deinit(&state)
	_ = State_openAdminConfirm(&state, RANK_TEST_SERVER, .Ban, RANK_TEST_LOWER)
	view := buildServerSettingsView(&state).admin
	testing.expect(
		t,
		view.confirm.fieldLabel == "Reason (optional)" &&
		view.confirm.missing == "" &&
		State_submitAdminConfirm(&state) &&
		adminSendBridgeTestLast.action == .Ban &&
		adminSendBridgeTestLast.reason == "",
		"expected an admin's ban without a reason, as before",
	)
}

// Which parts of the Admin section each permission opens; the rest of it stays admins'.
@(test)
testAdminSectionPartsByPermission :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := rankTestState({.KickMembers})
	defer State_deinit(&state)
	testing.expect(t, State_openServerSettings(&state, RANK_TEST_SERVER), "expected the screen")
	parts :: proc(state: ^State) -> string {
		view := buildServerSettingsView(state).admin
		names := make([dynamic]string, 0, context.temp_allocator)
		if view.visible {append(&names, "section")}
		if view.isAdmin {append(&names, "admin")}
		if view.showMembers {append(&names, "members")}
		if view.showRoles {append(&names, "roles")}
		if view.showRooms {append(&names, "rooms")}
		if view.showReports {append(&names, "reports")}
		if view.registration.showMode {append(&names, "mode")}
		if view.registration.showInvites {append(&names, "invites")}
		if view.registration.showRequests {append(&names, "requests")}
		assert(view.showMembers == (len(view.members) > 0), "expected members only when shown")
		assert(view.showRoles == (len(view.roles) > 0), "expected roles only when shown")
		return strings.join(names[:], ",", context.temp_allocator)
	}
	for permission in common.SERVER_PERMISSIONS_ASSIGNABLE {
		expected := ""
		#partial switch permission {
		case .KickMembers, .BanMembers, .RenameMembers:
			expected = "section,members"
		case .ManageRoles:
			expected = "section,members,roles"
		case .ManageRooms, .ManageRoomMembers:
			expected = "section,rooms"
		case .CreateInvites:
			expected = "section,invites"
		case .ApproveRegistrations:
			expected = "section,requests"
		case .ManageMessages:
			// Used from a message's menu, and for the reports of the rooms it is in (#267).
			expected = "section,reports"
		}
		rankTestPermissions(&state, {permission})
		testExpectString(t, parts(&state), expected, fmt.tprintf("%v", permission))
	}
	rankTestPermissions(&state, {.KickMembers})
	note := buildServerSettingsView(&state).admin.note
	testing.expectf(
		t,
		strings.contains(note, "rank below your highest role, mods."),
		"expected the note to name the role that decides, got %q",
		note,
	)
}

// The Roles list for a holder of ManageRoles: what is above stays readable and locked, what is
// below can be edited within one's own permissions, given to people below, and ordered.
@(test)
testRankDecidesTheRoleControls :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testHoldLock(t, &adminSendBridgeTestMutex, testAdminRestore)
	testAdminUseStub()
	state := rankTestState({.ManageRoles, .KickMembers})
	defer State_deinit(&state)
	testing.expect(t, State_openServerSettings(&state, RANK_TEST_SERVER), "expected the screen")

	rows := buildServerSettingsView(&state).admin.roles
	text := make([dynamic]string, 0, context.temp_allocator)
	for row in rows {
		assert(row.edit.enabled || len(row.edit.reason) > 0, "expected a reason on a locked role")
		append(
			&text,
			fmt.tprintf(
				"%s%s%s%s%s",
				row.name,
				row.isOwn ? "*" : "",
				row.edit.enabled ? " edit" : "",
				row.up.enabled ? " up" : "",
				row.down.enabled ? " down" : "",
			),
		)
	}
	testExpectString(
		t,
		strings.join(text[:], "|", context.temp_allocator),
		"admin|seniors|mods*|helpers edit down|guests edit up",
		"the roles with one's own, and what can be done with each",
	)

	// Not one's own role, nor one above, nor by a stale click.
	testing.expect(
		t,
		!State_openRoleEditor(&state, RANK_TEST_SERVER, 1) &&
		!State_openRoleEditor(&state, RANK_TEST_SERVER, 2) &&
		!State_openRoleEditor(&state, RANK_TEST_SERVER, 3) &&
		!State_moveRole(&state, RANK_TEST_SERVER, 3, true) &&
		!State_moveRole(&state, RANK_TEST_SERVER, 4, true) &&
		!State_moveRole(&state, RANK_TEST_SERVER, 5, false) &&
		adminSendBridgeTestCount == 0,
		"expected roles at or above one's rank locked, and no place above it",
	)

	// The form: a permission one lacks cannot be added or taken away, and a role that gives one
	// cannot be deleted.
	testing.expect(t, State_openRoleEditor(&state, RANK_TEST_SERVER, 5), "expected guests' form")
	editor := &state.serverSettings.roleEditor
	State_toggleRoleEditorPermission(&state, .CreateInvites)
	State_toggleRoleEditorPermission(&state, .ManageRooms)
	State_toggleRoleEditorPermission(&state, .KickMembers)
	testing.expectf(
		t,
		editor.permissions == {.CreateInvites, .KickMembers},
		"expected only a permission one holds to change, got %v",
		editor.permissions,
	)
	form := buildRoleEditorView(&state)
	for row in form.permissions {
		testing.expectf(
			t,
			row.enabled == (row.permission == .ManageRoles || row.permission == .KickMembers) &&
			(row.enabled || row.note == ROLE_PERMISSION_NOT_HELD_NOTE),
			"expected %v to follow one's own permissions",
			row.permission,
		)
	}
	testing.expect(
		t,
		form.canDelete &&
		!form.deleteControl.enabled &&
		!State_deleteRoleEditorRole(&state) &&
		!editor.confirmDelete,
		"expected no delete of a role that gives what one lacks",
	)
	_ = State_openRoleEditor(&state, RANK_TEST_SERVER, 4)
	testing.expect(
		t,
		!State_deleteRoleEditorRole(&state) && State_deleteRoleEditorRole(&state),
		"expected helpers deleted with two clicks",
	)
	testing.expect(
		t,
		adminSendBridgeTestLast.action == .DeleteRole && adminSendBridgeTestLast.roleID == 4,
		"expected the delete sent",
	)

	// The picker: given only below one's rank and within one's permissions, taken away from
	// anyone below.
	testing.expect(
		t,
		!State_openMemberRoles(&state, RANK_TEST_SERVER, RANK_TEST_EQUAL) &&
		State_openMemberRoles(&state, RANK_TEST_SERVER, RANK_TEST_PLAIN),
		"expected the picker for someone below",
	)
	picker := make([dynamic]string, 0, context.temp_allocator)
	for row in buildAdminMemberRoleRows(&state, RANK_TEST_SERVER, RANK_TEST_PLAIN) {
		append(&picker, fmt.tprintf("%s:%s", row.name, row.reason))
	}
	testExpectString(
		t,
		strings.join(picker[:], "|", context.temp_allocator),
		fmt.tprintf(
			"seniors:%s|mods:%s|helpers:|guests:%s",
			ROLE_REASON_RANK,
			ROLE_REASON_RANK,
			ROLE_REASON_NOT_HELD,
		),
		"which roles can be given",
	)
	count := adminSendBridgeTestCount
	testing.expect(
		t,
		!State_toggleMemberRole(&state, RANK_TEST_SERVER, RANK_TEST_PLAIN, 2) &&
		!State_toggleMemberRole(&state, RANK_TEST_SERVER, RANK_TEST_PLAIN, 3) &&
		!State_toggleMemberRole(&state, RANK_TEST_SERVER, RANK_TEST_PLAIN, 5) &&
		!State_toggleMemberRole(&state, RANK_TEST_SERVER, RANK_TEST_SELF, 4) &&
		!State_toggleMemberRole(&state, RANK_TEST_SERVER, RANK_TEST_EQUAL, 5) &&
		adminSendBridgeTestCount == count,
		"expected roles out of reach never sent",
	)
	testing.expect(
		t,
		State_toggleMemberRole(&state, RANK_TEST_SERVER, RANK_TEST_PLAIN, 4) &&
		adminSendBridgeTestLast.action == .SetUserRoles &&
		adminSendBridgeTestLast.roleIDCount == 1 &&
		State_toggleMemberRole(&state, RANK_TEST_SERVER, RANK_TEST_LOWER, 4) &&
		adminSendBridgeTestLast.roleIDCount == 0,
		"expected helpers given and taken away",
	)

	// ManageRoles goes: so do the form and the picker.
	_ = State_openRoleEditor(&state, RANK_TEST_SERVER, 4)
	rankTestPermissions(&state, {.KickMembers})
	testing.expect(
		t,
		!editor.open && state.serverSettings.memberRolesUserID == 0,
		"expected the role forms closed with the permission",
	)
}

// Up and Down: the order an admin and a manager can make, one move at a time, and the keyboard's
// pick, which stays with the role as the server's new list arrives.
@(test)
testRoleOrderMoves :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testHoldLock(t, &adminSendBridgeTestMutex, testAdminRestore)
	testAdminUseStub()
	state := rankTestState({}, isAdmin = true)
	defer State_deinit(&state)
	testing.expect(t, State_openServerSettings(&state, RANK_TEST_SERVER), "expected the screen")

	Move :: struct {
		roleID, below: int,
		up:            bool,
	}
	// admin 1, seniors 2, mods 3, helpers 4, guests 5. below 0: not possible.
	for move in ([?]Move {
			{1, 0, true},
			{1, 0, false},
			{2, 0, true}, // Highest below admin already
			{2, 3, false},
			{3, 1, true}, // To the top: below admin
			{3, 4, false},
			{5, 3, true},
			{5, 0, false},
			{77, 0, true},
		}) {
		below, ok := State_roleMoveTarget(&state, RANK_TEST_SERVER, move.roleID, move.up)
		testing.expectf(
			t,
			ok == (move.below > 0) && below == move.below,
			"role %d up %v: expected below %d, got %d %v",
			move.roleID,
			move.up,
			move.below,
			below,
			ok,
		)
	}

	testing.expect(t, State_moveRole(&state, RANK_TEST_SERVER, 4, true), "expected helpers up")
	testing.expect(
		t,
		adminSendBridgeTestLast ==
		AdminRequest{action = .MoveRole, roleID = 4, belowRoleID = 2} &&
		state.serverSettings.selectedRoleID == 4,
		fmt.tprintf("expected helpers below seniors, got %v", adminSendBridgeTestLast),
	)
	// The next move is relative to the order that this one makes, so it waits for the answer.
	testing.expect(
		t,
		!State_moveRole(&state, RANK_TEST_SERVER, 4, true) && adminSendBridgeTestCount == 1,
		"expected one move at a time",
	)
	// What comes of it shows at the role, not above the accounts.
	waiting := buildServerSettingsView(&state).admin
	testing.expect(
		t,
		waiting.statusOnRoles && waiting.statusRoleID == 4 && waiting.statusTone == .Pending,
		fmt.tprintf("expected the move's status by the roles, got %v", waiting.statusTone),
	)
	list := ClientTransportRuntimeEvent {
		kind     = .RoleListReceived,
		serverID = RANK_TEST_SERVER,
	}
	for id, index in ([?]int{1, 2, 4, 3, 5}) {
		append(
			&list.roles,
			common.RoleSummary {
				id = id,
				name = fmt.aprintf("role %d", id),
				builtin = id == 1,
				position = index,
			},
		)
	}
	State_applyRuntimeEvent(&state, &list)
	ClientTransportRuntimeEvent_deinit(&list)
	result := ClientTransportRuntimeEvent {
		kind        = .AdminActionResult,
		serverID    = RANK_TEST_SERVER,
		adminAction = .MoveRole,
		roleID      = 4,
		message     = strings.clone("Moved the role"),
	}
	State_applyRuntimeEvent(&state, &result)
	ClientTransportRuntimeEvent_deinit(&result)
	rows := buildServerSettingsView(&state).admin.roles
	testing.expect(
		t,
		rows[2].roleID == 4 && rows[2].selected && !rows[3].selected,
		"expected the list in its new order with the moved role picked",
	)
	below, ok := State_roleMoveTarget(&state, RANK_TEST_SERVER, 4, true)
	testing.expect(t, ok && below == 1, "expected the next move up to be below admin")

	// The arrow keys: up and down the list as it is now, and not past its ends.
	State_selectNextRole(&state, RANK_TEST_SERVER, false)
	testing.expect(t, state.serverSettings.selectedRoleID == 3, "expected the next one down")
	State_selectNextRole(&state, RANK_TEST_SERVER, false)
	State_selectNextRole(&state, RANK_TEST_SERVER, false)
	testing.expect(t, state.serverSettings.selectedRoleID == 5, "expected the last one")
	State_selectRole(&state, 0)
	State_selectNextRole(&state, RANK_TEST_SERVER, true)
	testing.expect(t, state.serverSettings.selectedRoleID == 1, "expected to start at the top")
}
