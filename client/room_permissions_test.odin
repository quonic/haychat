#+feature dynamic-literals
package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"

// Room permissions and role rooms on the client (protocol 24, room_permissions.odin): what the
// room list's myPermissions turns on and off (the composer, voice, the Edit form), the
// Permissions page and the access role picker through their bridges, and the harness commands
// and events.

ROOM_PERMISSIONS_TEST_SELF :: 3
ROOM_PERMISSIONS_TEST_ROLE :: 5

@(private = "file")
roomPermissionsTestState :: proc(
	serverID: int,
	permissions: common.ServerPermissions = {},
	isAdmin := false,
) -> State {
	state := testUpdateStateForServer(testRoomAdminServer(serverID))
	event := ClientTransportRuntimeEvent {
		kind        = .Connected,
		serverID    = serverID,
		userID      = ROOM_PERMISSIONS_TEST_SELF,
		nickname    = strings.clone(state.config.display_name),
		isAdmin     = isAdmin,
		permissions = permissions,
	}
	State_applyRuntimeEvent(&state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	roles := ClientTransportRuntimeEvent {
		kind     = .RoleListReceived,
		serverID = serverID,
	}
	append(
		&roles.roles,
		common.RoleSummary {
			id = 1,
			name = strings.clone("admin"),
			permissions = common.SERVER_PERMISSIONS_ALL,
			builtin = true,
		},
		common.RoleSummary{id = ROOM_PERMISSIONS_TEST_ROLE, name = strings.clone("speakers")},
	)
	State_applyRuntimeEvent(&state, &roles)
	ClientTransportRuntimeEvent_deinit(&roles)
	return state
}

roomPermissionsBridgeTestMutex: sync.Mutex
roomPermissionsBridgeTestRequests: [dynamic]RoomPermissionsRequest

// Records the requests of this file's servers (2401..2409) only: opening the room editor
// fetches grants too, and other tests open it on other servers while this stub is installed.
@(private = "file")
roomPermissionsBridgeTestStub :: proc(
	transport: ^ClientServerTransport,
	request: RoomPermissionsRequest,
) -> bool {
	if transport.serverID < 2401 || transport.serverID > 2409 {
		return ClientServerTransport_sendRoomPermissions(transport, request)
	}
	append(&roomPermissionsBridgeTestRequests, request)
	return true
}

@(private = "file")
roomPermissionsTestGrants :: proc(
	state: ^State,
	serverID, roomID: int,
	everyone: common.RoomPermissions,
	roles: []common.RoomRoleGrant,
	accessRoleIDs: []int,
	mine: common.RoomPermissions,
) {
	event := ClientTransportRuntimeEvent {
		kind = .RoomPermissionsReceived,
		serverID = serverID,
		roomID = roomID,
		roomPermissions = {roomId = roomID, everyone = everyone, myPermissions = mine},
	}
	append(&event.roomPermissions.roles, ..roles)
	append(&event.roomPermissions.accessRoleIds, ..accessRoleIDs)
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(test)
testRoomPermissionsGateTheComposerAndVoice :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := roomPermissionsTestState(2401)
	defer State_deinit(&state)
	testApplyNamedRooms(
		&state,
		2401,
		{id = 1, name = "general"},
		{id = 2, name = "announcements", myPermissions = {.SpeakInVoice}},
		{id = 3, name = "stage", myPermissions = {.SendMessages}},
	)

	view := buildRoomView(&state)
	testing.expect(t, view.allowsChat, "expected #general to take messages")
	State_switchToChannel(&state, 2401, 2)
	view = buildRoomView(&state)
	testing.expect(
		t,
		!view.allowsChat && view.voiceOnlyNote == ROOM_SEND_NOT_PERMITTED_NOTE,
		fmt.tprintf("expected a read-only room, got %v", view.voiceOnlyNote),
	)
	testing.expect(t, !view.canEditRoom, "expected no Edit without EditRoom")
	draft := State_selectedRoomDraft(&state)
	append(draft, "hello")
	State_sendChannelChat(&state)
	testing.expect(
		t,
		state.chat_status_message == ROOM_SEND_NOT_PERMITTED_NOTE &&
		string(State_selectedRoomDraft(&state)[:]) == "hello",
		"expected the send refused locally with the draft kept",
	)

	// Server permissions imply room ones: ManageRoomMembers gives ManageMembers everywhere.
	testing.expect(
		t,
		State_roomPermissions(&state, 2401, 2) == {.SpeakInVoice},
		"expected only the room's own grant",
	)

	// Voice in a room without SpeakInVoice: joined, muted, and told why.
	state.voice.status = .Joined
	state.voice.serverID = 2401
	state.voice.roomID = 3
	State_voiceApplySpeakPermission(&state)
	bar := buildVoiceBarView(&state)
	testing.expect(
		t,
		state.voice.speakDenied && bar.speakDenied && bar.note == VOICE_SPEAK_NOT_PERMITTED_NOTE,
		fmt.tprintf("expected voice to say it cannot speak, got %q", bar.note),
	)
	// A new room list that grants it again lifts it.
	testApplyNamedRooms(&state, 2401, {id = 1, name = "general"}, {id = 3, name = "stage"})
	testing.expect(t, !state.voice.speakDenied, "expected speaking allowed after the grant")
	state.voice = {}
}

@(test)
testRoomPermissionsFollowServerPermissionsAndEdits :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := roomPermissionsTestState(2402, {.ManageRoomMembers})
	defer State_deinit(&state)
	testApplyNamedRooms(&state, 2402, {id = 1, name = "general", myPermissions = {.EditRoom}})
	testing.expect(
		t,
		State_roomPermissions(&state, 2402, 1) == {.EditRoom, .ManageMembers},
		"expected ManageRoomMembers to imply ManageMembers",
	)
	testing.expect(t, State_canEditRoom(&state, 2402, 1), "expected EditRoom to allow editing")
	testing.expect(
		t,
		State_roomGrantable(&state, 2402, 1) == {.EditRoom, .ManageMembers},
		"expected only held bits grantable without ManageRooms",
	)

	// ServerEditRoom carries no permissions: the room keeps the list's.
	edited := ClientTransportRuntimeEvent {
		kind = .RoomEdited,
		serverID = 2402,
		roomID = 1,
		room = {
			id = 1,
			name = strings.clone("lobby"),
			description = strings.clone(""),
			roomType = .ChatAndVoice,
			access = .Public,
		},
	}
	State_applyRuntimeEvent(&state, &edited)
	ClientTransportRuntimeEvent_deinit(&edited)
	room := State_knownRoom(&state, 2402, 1)
	testing.expect(
		t,
		room != nil && room.name == "lobby" && room.myPermissions == {.EditRoom},
		"expected the edit to keep myPermissions",
	)

	// An admin holds every room permission.
	admin := roomPermissionsTestState(2403, {}, isAdmin = true)
	defer State_deinit(&admin)
	testApplyNamedRooms(&admin, 2403, {id = 1, name = "general", myPermissions = {.SendMessages}})
	testing.expect(
		t,
		State_roomPermissions(&admin, 2403, 1) == common.ROOM_PERMISSIONS_ALL,
		"expected an admin to hold every room permission",
	)
}

// ManageMessages (protocol 45, #154): who may moderate a room's messages, and whose. It follows
// the room list, ServerAccountUpdated and the directory, so the message menu does too.
@(test)
testManageMessagesDecidesWhoModeratesARoom :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	SERVER :: 2407
	BOB :: 8
	CAROL :: 9 // An admin.
	state := roomPermissionsTestState(SERVER)
	defer State_deinit(&state)
	testApplyUserList(
		&state,
		SERVER,
		{
			id = ROOM_PERMISSIONS_TEST_SELF,
			nickname = "self",
			isOnline = true,
			roleIds = testRoleIDs(2),
		},
		{id = BOB, nickname = "bob", isOnline = true},
		{id = CAROL, nickname = "carol", isOnline = true, isAdmin = true},
	)
	// ManageMessages comes from a role, and bob, who has none, ranks below it (protocol 47).
	testApplyRoles(&state, SERVER, {"admin", {}}, {"mods", {}})
	expect :: proc(
		t: ^testing.T,
		state: ^State,
		what: string,
		rooms: [3]bool, // Rooms 1, 2 and 3: bob's messages.
		carolInOne := false,
	) {
		for expected, index in rooms {
			testing.expectf(
				t,
				State_moderatesRoomMessages(state, SERVER, index + 1) == expected &&
				State_moderatesRoomMessagesOf(state, SERVER, index + 1, BOB) == expected &&
				// One's own, though nobody outranks themselves.
				State_moderatesRoomMessagesOf(
					state,
					SERVER,
					index + 1,
					ROOM_PERMISSIONS_TEST_SELF,
				) ==
					expected,
				"%s: expected room %d to be %v",
				what,
				index + 1,
				expected,
			)
		}
		testing.expectf(
			t,
			State_moderatesRoomMessagesOf(state, SERVER, 1, CAROL) == carolInOne,
			"%s: expected an admin's message in room 1 to be %v",
			what,
			carolInOne,
		)
	}
	general := common.RoomSummary{id = 1, name = "general"}
	stage := common.RoomSummary{id = 2, name = "stage"}
	testApplyNamedRooms(&state, SERVER, general, stage)
	expect(t, &state, "a plain member", {false, false, false})

	// Granted in one room, by a new room list: only there.
	general.myPermissions = common.ROOM_PERMISSIONS_DEFAULT + {.ManageMessages}
	testApplyNamedRooms(&state, SERVER, general, stage)
	expect(t, &state, "granted in room 1", {true, false, false})
	general.myPermissions = common.ROOM_PERMISSIONS_DEFAULT
	testApplyNamedRooms(&state, SERVER, general, stage)
	expect(t, &state, "taken away again", {false, false, false})

	// The server permission implies it in every room the account is in (3 it is not in).
	account := ClientTransportRuntimeEvent {
		kind        = .AccountUpdated,
		serverID    = SERVER,
		nickname    = strings.clone("self"),
		permissions = {.ManageMessages},
	}
	State_applyRuntimeEvent(&state, &account)
	testing.expect(
		t,
		State_roomPermissions(&state, SERVER, 2) ==
		common.ROOM_PERMISSIONS_DEFAULT + {.ManageMessages},
		"expected the server permission to imply the room's",
	)
	expect(t, &state, "the server permission", {true, true, false})
	account.isAdmin = true
	account.permissions = {}
	State_applyRuntimeEvent(&state, &account)
	expect(t, &state, "an admin", {true, true, true}, carolInOne = true)
	account.isAdmin = false
	State_applyRuntimeEvent(&state, &account)
	ClientTransportRuntimeEvent_deinit(&account)
	expect(t, &state, "the role taken away", {false, false, false})
}

// The Permissions page and ManageMessages: a column of its own, granted to roles only, and by a
// room editor only when they hold it (ManageRooms does not imply it).
@(test)
testManageMessagesIsForRolesOnThePermissionsPage :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	roomPermissionsTestUseBridge(t)
	COLUMN :: 7
	assert(ROOM_PERMISSION_ORDER[COLUMN] == .ManageMessages, "expected it to be the last column")
	Case :: struct {
		what:        string,
		permissions: common.ServerPermissions,
		isAdmin:     bool,
		mine:        common.RoomPermissions,
		grantable:   bool,
	}
	cases := [?]Case {
		{"an admin", {}, true, common.ROOM_PERMISSIONS_ALL, true},
		{"a room editor who holds it", {}, false, {.EditRoom, .ManageMessages}, true},
		{"a room editor who does not", {}, false, {.EditRoom}, false},
		{"ManageRooms alone", {.ManageRooms}, false, {.EditRoom}, false},
		{"ManageRooms with ManageMessages", {.ManageRooms, .ManageMessages}, false, {}, true},
	}
	for c in cases {
		clear(&roomPermissionsBridgeTestRequests)
		state := roomPermissionsTestState(2408, c.permissions, c.isAdmin)
		defer State_deinit(&state)
		testApplyNamedRooms(&state, 2408, {id = 2, name = "stage", myPermissions = c.mine})
		State_openRoomPermissions(&state, 2408, 2)
		roomPermissionsTestGrants(
			&state,
			2408,
			2,
			common.ROOM_PERMISSIONS_DEFAULT,
			{{roleId = ROOM_PERMISSIONS_TEST_ROLE, permissions = {.SendMessages}}},
			nil,
			c.mine,
		)
		view := buildRoomPermissionsView(&state)
		testing.expectf(
			t,
			len(view.rows) == 2 &&
			!view.rows[0].cells[COLUMN].enabled &&
			!view.rows[0].cells[COLUMN].checked &&
			view.rows[1].cells[COLUMN].enabled == c.grantable,
			"%s: expected Everyone's cell off and the role's to be %v, got %v",
			c.what,
			c.grantable,
			view.rows,
		)
		State_toggleRoomEditorGrant(&state, 0, .ManageMessages)
		State_toggleRoomEditorGrant(&state, ROOM_PERMISSIONS_TEST_ROLE, .ManageMessages)
		State_saveRoomEditorPermissions(&state)
		saved := roomPermissionsBridgeTestRequests[len(roomPermissionsBridgeTestRequests) - 1]
		if c.grantable {
			testing.expectf(
				t,
				saved.set &&
				saved.everyone == common.ROOM_PERMISSIONS_DEFAULT &&
				saved.roleCount == 1 &&
				saved.roles[0].permissions == {.SendMessages, .ManageMessages},
				"%s: expected the bit granted to the role only, got %v",
				c.what,
				saved,
			)
		} else {
			testing.expectf(
				t,
				!saved.set || saved.roles[0].permissions == {.SendMessages},
				"%s: expected no grant of it, got %v",
				c.what,
				saved,
			)
		}
	}
}

@(test)
testRoomPermissionsPageSendsThroughTheBridge :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	roomPermissionsTestUseBridge(t)

	// A member holding EditRoom and SendMessages, no server permission.
	state := roomPermissionsTestState(2404)
	defer State_deinit(&state)
	testApplyNamedRooms(
		&state,
		2404,
		{id = 1, name = "general"},
		{id = 2, name = "stage", myPermissions = {.SendMessages, .EditRoom}},
	)
	State_openRoomPermissions(&state, 2404, 2)
	testing.expect(
		t,
		state.roomEditor.mode == .Permissions &&
		len(roomPermissionsBridgeTestRequests) == 1 &&
		!roomPermissionsBridgeTestRequests[0].set &&
		roomPermissionsBridgeTestRequests[0].roomID == 2,
		"expected the page to fetch the room's grants",
	)
	view := buildRoomPermissionsView(&state)
	testing.expect(t, view.visible && !view.loaded, "expected the page to wait for the grants")

	roomPermissionsTestGrants(
		&state,
		2404,
		2,
		common.ROOM_PERMISSIONS_DEFAULT,
		{{roleId = ROOM_PERMISSIONS_TEST_ROLE, permissions = {.EditRoom}}},
		nil,
		{.SendMessages, .EditRoom},
	)
	view = buildRoomPermissionsView(&state)
	testing.expect(
		t,
		view.loaded && len(view.rows) == 2 && view.rows[1].label == "speakers",
		fmt.tprintf("expected Everyone and speakers, got %v", view.rows),
	)
	// Send (index 0) and Edit room (3) may change; Speak (1) and Manage members (2) may not.
	testing.expect(
		t,
		view.rows[0].cells[0].enabled &&
		view.rows[0].cells[0].checked &&
		!view.rows[0].cells[1].enabled &&
		!view.rows[0].cells[2].enabled &&
		view.rows[1].cells[3].checked,
		fmt.tprintf("expected only held bits offered, got %v", view.rows[0].cells),
	)

	State_toggleRoomEditorGrant(&state, 0, .SendMessages)
	State_toggleRoomEditorGrant(&state, 0, .SpeakInVoice) // not grantable: no change
	State_toggleRoomEditorGrant(&state, ROOM_PERMISSIONS_TEST_ROLE, .SendMessages)
	State_saveRoomEditorPermissions(&state)
	testing.expect(
		t,
		len(roomPermissionsBridgeTestRequests) == 2 && state.roomEditor.pending == .Permissions,
		"expected the save to go out",
	)
	saved := roomPermissionsBridgeTestRequests[1]
	testing.expect(
		t,
		saved.set &&
		saved.roomID == 2 &&
		saved.everyone == {.SpeakInVoice, .AttachFiles, .ShareCamera, .ShareScreen} &&
		saved.roleCount == 1 &&
		saved.roles[0].roleId == ROOM_PERMISSIONS_TEST_ROLE &&
		saved.roles[0].permissions == {.SendMessages, .EditRoom},
		fmt.tprintf("expected a read-only everyone and the role's two bits, got %v", saved),
	)

	roomPermissionsTestGrants(
		&state,
		2404,
		2,
		saved.everyone,
		{{roleId = ROOM_PERMISSIONS_TEST_ROLE, permissions = {.SendMessages, .EditRoom}}},
		nil,
		{.SendMessages, .EditRoom},
	)
	testing.expect(
		t,
		state.roomEditor.pending == .None &&
		state.roomEditor.notice == "Saved the room's permissions." &&
		state.roomEditor.grantsEveryone == saved.everyone,
		"expected the answer to finish the save",
	)
}

@(test)
testRoleRoomAccessRolesInTheForms :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	testHoldLock(t, &roomAdminSendBridgeTestMutex, testRoomAdminRestore)
	testRoomAdminUseStub()
	roomPermissionsTestUseBridge(t)
	captured: RoomAdminRequest
	roomAdminSendBridge = roomPermissionsTestCaptureAdminRequest

	state := roomPermissionsTestState(2405, {.ManageRooms})
	defer State_deinit(&state)
	testApplyNamedRooms(&state, 2405, {id = 1, name = "general"})
	State_openRoomCreator(&state)
	append(&state.roomEditor.name, "crew")
	State_setRoomEditorAccess(&state, .Role)
	view := buildRoomEditorView(&state)
	testing.expect(
		t,
		view.showAccessRoles &&
		len(view.accessRoles) == 1 &&
		view.accessRoles[0].roleID == ROOM_PERMISSIONS_TEST_ROLE &&
		!view.showEncrypt,
		fmt.tprintf("expected the speakers role offered and no encryption, got %v", view),
	)
	State_submitRoomEditor(&state)
	testing.expect(
		t,
		state.roomEditor.error == "Choose the roles whose holders are the room's members.",
		fmt.tprintf("expected a Role room to need a role, got %q", state.roomEditor.error),
	)
	State_toggleRoomEditorAccessRole(&state, ROOM_PERMISSIONS_TEST_ROLE)
	State_submitRoomEditor(&state)
	captured = roomPermissionsTestLastAdminRequest
	testing.expect(
		t,
		captured.kind == .Create &&
		captured.access == .Role &&
		captured.accessRoleCount == 1 &&
		captured.accessRoleIDs[0] == ROOM_PERMISSIONS_TEST_ROLE,
		fmt.tprintf("expected a Role room with the speakers role, got %v", captured),
	)

	// Editing a Role room waits for its access roles, then repeats them.
	testApplyNamedRooms(
		&state,
		2405,
		{id = 1, name = "general"},
		{id = 4, name = "crew", access = .Role},
	)
	State_openRoomEditor(&state, 4)
	State_submitRoomEditor(&state)
	testing.expect(
		t,
		state.roomEditor.error == "The room's roles have not arrived yet. Try again.",
		fmt.tprintf("expected the edit to wait, got %q", state.roomEditor.error),
	)
	roomPermissionsTestGrants(
		&state,
		2405,
		4,
		common.ROOM_PERMISSIONS_DEFAULT,
		nil,
		{ROOM_PERMISSIONS_TEST_ROLE},
		{.EditRoom},
	)
	State_submitRoomEditor(&state)
	captured = roomPermissionsTestLastAdminRequest
	testing.expect(
		t,
		captured.kind == .Edit &&
		captured.roomID == 4 &&
		captured.access == .Role &&
		captured.accessRoleCount == 1 &&
		captured.accessRoleIDs[0] == ROOM_PERMISSIONS_TEST_ROLE,
		fmt.tprintf("expected the edit to repeat the access roles, got %v", captured),
	)
	testing.expect(
		t,
		State_sendCreateRoom(&state, 2405, "x", "", .Chat, .Role, encrypted = true) ==
		common.ROOM_ENCRYPTED_ROLE_MESSAGE,
		"expected an encrypted Role room refused",
	)
}

roomPermissionsTestLastAdminRequest: RoomAdminRequest

@(private = "file")
roomPermissionsTestCaptureAdminRequest :: proc(
	transport: ^ClientServerTransport,
	request: RoomAdminRequest,
) -> bool {
	if transport.serverID < 2401 || transport.serverID > 2409 {
		return ClientServerTransport_sendRoomAdminRequest(transport, request)
	}
	roomPermissionsTestLastAdminRequest = request
	return true
}

@(test)
testHeadlessRoomPermissionCommandsAndEvents :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	permissions, ok := headlessParseRoomPermissions("send,edit-room")
	testing.expect(t, ok && permissions == {.SendMessages, .EditRoom}, "expected two permissions")
	messages, messagesOK := headlessParseRoomPermissions("manage-messages")
	testing.expect(t, messagesOK && messages == {.ManageMessages}, "expected manage-messages")
	_, bad := headlessParseRoomPermissions("send,fly")
	testing.expect(t, !bad, "expected an unknown permission refused")

	event := ClientTransportRuntimeEvent {
		kind = .RoomPermissionsReceived,
		serverID = 7,
		roomID = 4,
		roomPermissions = {roomId = 4, everyone = {.SpeakInVoice}, myPermissions = {.EditRoom}},
	}
	defer ClientTransportRuntimeEvent_deinit(&event)
	append(
		&event.roomPermissions.roles,
		common.RoomRoleGrant{roleId = 5, permissions = {.SendMessages, .ManageMembers}},
	)
	append(&event.roomPermissions.accessRoleIds, 5)
	line, kind, rendered := headlessRenderRuntimeEvent(&event)
	defer delete(line)
	testing.expect(t, rendered && kind == .RoomPermissions, "expected a room_permissions event")
	testExpectString(
		t,
		line,
		`{"event":"room_permissions","serverID":7,"roomID":4,"everyone":["speak"],` +
		`"roles":[{"roleID":5,"permissions":["send","manage-members"]}],"accessRoleIDs":[5],` +
		`"myPermissions":["edit-room"]}`,
		"the room_permissions JSON",
	)

	roomPermissionsTestUseBridge(t)
	builder := strings.builder_make()
	harness := testHeadlessHarness(&builder, 2406)
	defer testHeadlessHarnessDeinit(&harness, &builder)
	testApplyConnectedAs(&harness.state, 2406, ROOM_PERMISSIONS_TEST_SELF, true)
	_ = testHeadlessTakeOutput(&builder)
	headlessHandleLine(&harness, "room-permissions-set 4 speak 5=send,manage-members 6=none")
	testExpectString(
		t,
		testHeadlessTakeOutput(&builder),
		`{"ok":true,"cmd":"room-permissions-set","serverID":2406,"roomID":4}` + "\n",
		"the room-permissions-set result",
	)
	testing.expect(
		t,
		len(roomPermissionsBridgeTestRequests) == 1 &&
		roomPermissionsBridgeTestRequests[0].everyone == {.SpeakInVoice} &&
		roomPermissionsBridgeTestRequests[0].roleCount == 1 &&
		roomPermissionsBridgeTestRequests[0].roles[0].permissions ==
			{.SendMessages, .ManageMembers},
		"expected one role grant sent (an empty one is left out)",
	)
	headlessHandleLine(&harness, "room-permissions-set 4 fly")
	output := testHeadlessTakeOutput(&builder)
	testing.expect(
		t,
		strings.contains(output, `"ok":false`) && strings.contains(output, "usage:"),
		fmt.tprintf("expected a usage error, got %s", output),
	)
}

// ── Following other managers (#112) ───────────────────────────────

// Takes the bridge for one test and gives it back.
@(private = "file")
roomPermissionsTestUseBridge :: proc(t: ^testing.T) {
	testHoldLock(t, &roomPermissionsBridgeTestMutex, roomPermissionsTestRestoreBridge)
	roomPermissionsSendBridge = roomPermissionsBridgeTestStub
}

@(private = "file")
roomPermissionsTestRestoreBridge :: proc() {
	roomPermissionsSendBridge = ClientServerTransport_sendRoomPermissions
	delete(roomPermissionsBridgeTestRequests)
	roomPermissionsBridgeTestRequests = nil
}

// ServerAdminRoomChanged for the room #stage (2) of these tests.
@(private = "file")
roomPermissionsTestChanged :: proc(
	state: ^State,
	serverID: int,
	change: common.AdminRoomChange = .Permissions,
) {
	event := ClientTransportRuntimeEvent {
		kind            = .AdminRoomChanged,
		serverID        = serverID,
		roomID          = 2,
		adminRoomChange = change,
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// The server's answer with these grants of @everyone in #stage.
@(private = "file")
roomPermissionsTestAnswer :: proc(
	state: ^State,
	serverID: int,
	everyone: common.RoomPermissions,
	roles: []common.RoomRoleGrant = nil,
) {
	roomPermissionsTestGrants(state, serverID, 2, everyone, roles, nil, {})
}

// The Permissions page of #stage, open and loaded with everyone's grants.
@(private = "file")
roomPermissionsTestOpenPage :: proc(
	serverID: int,
	everyone: common.RoomPermissions,
) -> State {
	state := roomPermissionsTestState(serverID, {.ManageRooms})
	testApplyNamedRooms(&state, serverID, {id = 1, name = "general"}, {id = 2, name = "stage"})
	State_openRoomPermissions(&state, serverID, 2)
	roomPermissionsTestAnswer(&state, serverID, everyone)
	assert(
		len(roomPermissionsBridgeTestRequests) == 1 &&
		state.roomEditor.grantsLoaded &&
		State_roomGrantsUnanswered(&state, serverID, 2) == 0,
		"expected the page loaded after one fetch",
	)
	return state
}

// A refused request on the server: any request, since the error does not say which.
@(private = "file")
roomPermissionsTestError :: proc(state: ^State, serverID: int, message: string) {
	event := ClientTransportRuntimeEvent {
		kind     = .ProtocolError,
		serverID = serverID,
		message  = strings.clone(message),
	}
	State_applyRuntimeEvent(state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// The page of #stage waits for nothing and has nothing to ask for.
@(private = "file")
roomPermissionsTestExpectIdle :: proc(
	t: ^testing.T,
	state: ^State,
	serverID: int,
	loc := #caller_location,
) {
	editor := &state.roomEditor
	unanswered := State_roomGrantsUnanswered(state, serverID, 2)
	testing.expect(
		t,
		unanswered == 0 &&
		!editor.grantsStale &&
		!editor.grantsSaveQueued &&
		editor.pending == .None,
		fmt.tprintf("expected an idle page, got %d unanswered and %v", unanswered, editor^),
		loc = loc,
	)
}

@(private = "file")
roomPermissionsTestExpectSent :: proc(
	t: ^testing.T,
	requests, saves: int,
	loc := #caller_location,
) {
	gotRequests, gotSaves := roomPermissionsTestSent()
	testing.expect(
		t,
		gotRequests == requests && gotSaves == saves,
		fmt.tprintf(
			"expected %d requests, %d of them saves, got %d and %d",
			requests,
			saves,
			gotRequests,
			gotSaves,
		),
		loc = loc,
	)
}

// How many requests went out, how many of them saves.
@(private = "file")
roomPermissionsTestSent :: proc() -> (requests: int, saves: int) {
	for request in roomPermissionsBridgeTestRequests {
		saves += request.set ? 1 : 0
	}
	return len(roomPermissionsBridgeTestRequests), saves
}

// Someone else's change reaches an open page: without unsaved changes it reloads quietly, with
// them it reloads and says so, so a save never replaces a change the page has not shown.
@(test)
testRoomPermissionsPageFollowsAnotherManagersChange :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	roomPermissionsTestUseBridge(t)
	state := roomPermissionsTestOpenPage(2407, common.ROOM_PERMISSIONS_DEFAULT)
	defer State_deinit(&state)
	editor := &state.roomEditor

	// A membership change says nothing about grants.
	roomPermissionsTestChanged(&state, 2407, .Members)
	testing.expect_value(t, len(roomPermissionsBridgeTestRequests), 1)

	// Without unsaved changes: fetched, shown, and nothing said.
	roomPermissionsTestChanged(&state, 2407)
	testing.expect_value(t, len(roomPermissionsBridgeTestRequests), 2)
	testing.expect(
		t,
		!roomPermissionsBridgeTestRequests[1].set &&
		roomPermissionsBridgeTestRequests[1].roomID == 2,
		"expected a fetch of the room's grants",
	)
	roomPermissionsTestAnswer(&state, 2407, {.SendMessages})
	testing.expect_value(t, editor.grantsEveryone, common.RoomPermissions{.SendMessages})
	testing.expect_value(t, editor.notice, "")

	// With them: the other manager's grants replace the draft, with the note.
	State_toggleRoomEditorGrant(&state, 0, .SpeakInVoice)
	State_toggleRoomEditorGrant(&state, ROOM_PERMISSIONS_TEST_ROLE, .AttachFiles)
	roomPermissionsTestChanged(&state, 2407)
	roomPermissionsTestAnswer(&state, 2407, {.AttachFiles})
	testing.expect_value(t, editor.grantsEveryone, common.RoomPermissions{.AttachFiles})
	testing.expect(
		t,
		roomEditorGrantsMatch(editor, State_findRoomGrants(&state, 2407, 2)^),
		"expected no unsaved change left",
	)
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_RELOADED_NOTE)

	// The note stays through another quiet reload, until the user goes on.
	roomPermissionsTestChanged(&state, 2407)
	roomPermissionsTestAnswer(&state, 2407, {.SpeakInVoice})
	testing.expect_value(t, editor.grantsEveryone, common.RoomPermissions{.SpeakInVoice})
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_RELOADED_NOTE)
	State_toggleRoomEditorGrant(&state, 0, .SendMessages)
	testing.expect_value(t, editor.notice, "")

	// The other manager made the very change this page has unsaved: nothing was lost.
	roomPermissionsTestChanged(&state, 2407)
	roomPermissionsTestAnswer(&state, 2407, {.SpeakInVoice, .SendMessages})
	testing.expect_value(t, editor.notice, "")

	// A change that left the grants as they were (an edit of the room) keeps the draft.
	State_toggleRoomEditorGrant(&state, 0, .AttachFiles)
	roomPermissionsTestChanged(&state, 2407, .Edited)
	roomPermissionsTestAnswer(&state, 2407, {.SpeakInVoice, .SendMessages})
	testing.expect_value(
		t,
		editor.grantsEveryone,
		common.RoomPermissions{.SpeakInVoice, .SendMessages, .AttachFiles},
	)
	testing.expect_value(t, editor.notice, "")

	// A deletion closes the page and forgets the grants.
	roomPermissionsTestChanged(&state, 2407, .Deleted)
	testing.expect_value(t, editor.mode, RoomEditorMode.Closed)
	testing.expect(
		t,
		State_findRoomGrants(&state, 2407, 2) == nil,
		"expected the grants forgotten",
	)
}

// This client's own save is announced to it like anyone's: the page keeps "Saved" and whatever
// the user changed since.
@(test)
testRoomPermissionsPageKnowsItsOwnSave :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	roomPermissionsTestUseBridge(t)
	state := roomPermissionsTestOpenPage(2404, common.ROOM_PERMISSIONS_DEFAULT)
	defer State_deinit(&state)
	editor := &state.roomEditor

	saved := common.ROOM_PERMISSIONS_DEFAULT - {.SendMessages}
	State_toggleRoomEditorGrant(&state, 0, .SendMessages)
	State_saveRoomEditorPermissions(&state)
	testing.expect_value(t, editor.pending, RoomEditorPending.Permissions)
	// The server's order: the answer, then the notice about the save.
	roomPermissionsTestAnswer(&state, 2404, saved)
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_SAVED_NOTE)
	roomPermissionsTestChanged(&state, 2404)
	requests, saves := roomPermissionsTestSent()
	testing.expect(
		t,
		requests == 3 && saves == 1,
		fmt.tprintf("expected the grants fetched again, got %d and %d", requests, saves),
	)
	roomPermissionsTestAnswer(&state, 2404, saved)
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_SAVED_NOTE)

	// Going on before the notice's answer comes keeps the new changes too.
	State_toggleRoomEditorGrant(&state, 0, .SpeakInVoice)
	State_saveRoomEditorPermissions(&state)
	saved -= {.SpeakInVoice}
	roomPermissionsTestAnswer(&state, 2404, saved)
	roomPermissionsTestChanged(&state, 2404)
	State_toggleRoomEditorGrant(&state, 0, .AttachFiles)
	roomPermissionsTestAnswer(&state, 2404, saved)
	testing.expect_value(t, editor.grantsEveryone, saved - {.AttachFiles})
	testing.expect_value(t, editor.notice, "")
	roomPermissionsTestExpectIdle(t, &state, 2404)
}

// A save never overtakes a change the page is still hearing about, and one that crossed it on
// the way to the server is reported.
@(test)
testRoomPermissionsSaveAndAnotherManagersChange :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	roomPermissionsTestUseBridge(t)
	state := roomPermissionsTestOpenPage(2405, common.ROOM_PERMISSIONS_DEFAULT)
	defer State_deinit(&state)
	editor := &state.roomEditor

	// Save while the notice's fetch runs: it waits, and goes when the answer drops the draft.
	State_toggleRoomEditorGrant(&state, 0, .SendMessages)
	roomPermissionsTestChanged(&state, 2405)
	State_saveRoomEditorPermissions(&state)
	_, saves := roomPermissionsTestSent()
	testing.expect(
		t,
		saves == 0 && editor.grantsSaveQueued,
		"expected the save to wait for the grants",
	)
	view := buildRoomPermissionsView(&state)
	testing.expect(t, view.busy && view.saveLabel == "Saving…", "expected the page busy")
	State_toggleRoomEditorGrant(&state, 0, .SpeakInVoice)
	testing.expect(
		t,
		.SpeakInVoice in editor.grantsEveryone,
		"expected no change to the draft being saved",
	)
	roomPermissionsTestAnswer(&state, 2405, {.AttachFiles})
	_, saves = roomPermissionsTestSent()
	testing.expect(
		t,
		saves == 0 && !editor.grantsSaveQueued && editor.pending == .None,
		"expected the stale save dropped",
	)
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_RELOADED_NOTE)
	testing.expect_value(t, editor.grantsEveryone, common.RoomPermissions{.AttachFiles})

	// The same with an answer that changes nothing: the save follows it.
	State_toggleRoomEditorGrant(&state, 0, .SendMessages)
	roomPermissionsTestChanged(&state, 2405, .Edited)
	State_saveRoomEditorPermissions(&state)
	roomPermissionsTestAnswer(&state, 2405, {.AttachFiles})
	_, saves = roomPermissionsTestSent()
	testing.expect(
		t,
		saves == 1 && editor.pending == .Permissions,
		"expected the queued save sent after the answer",
	)

	// Someone else's notice before this save's answer: this save replaced theirs.
	roomPermissionsTestChanged(&state, 2405)
	requests, _ := roomPermissionsTestSent()
	roomPermissionsTestAnswer(&state, 2405, {.AttachFiles, .SendMessages})
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_SAVED_OVER_NOTE)
	after, _ := roomPermissionsTestSent()
	testing.expect_value(t, after, requests + 1)
	// This save's own notice and both fetches change nothing any more.
	roomPermissionsTestChanged(&state, 2405)
	roomPermissionsTestAnswer(&state, 2405, {.AttachFiles, .SendMessages})
	roomPermissionsTestAnswer(&state, 2405, {.AttachFiles, .SendMessages})
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_SAVED_OVER_NOTE)
	roomPermissionsTestExpectIdle(t, &state, 2405)

	// An edit of the room announced meanwhile (its name, say) is nobody's save.
	State_toggleRoomEditorGrant(&state, 0, .SpeakInVoice)
	State_saveRoomEditorPermissions(&state)
	testing.expect_value(t, editor.pending, RoomEditorPending.Permissions)
	roomPermissionsTestChanged(&state, 2405, .Edited)
	all := common.RoomPermissions{.AttachFiles, .SendMessages, .SpeakInVoice}
	roomPermissionsTestAnswer(&state, 2405, all)
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_SAVED_NOTE)
	roomPermissionsTestAnswer(&state, 2405, all)
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_SAVED_NOTE)

	// Two notices in a row: one fetch at a time, and one more after the first answer, which
	// may be older than the second change.
	before, _ := roomPermissionsTestSent()
	roomPermissionsTestChanged(&state, 2405)
	roomPermissionsTestChanged(&state, 2405)
	after, _ = roomPermissionsTestSent()
	testing.expect_value(t, after, before + 1)
	roomPermissionsTestAnswer(&state, 2405, {.SendMessages})
	after, _ = roomPermissionsTestSent()
	testing.expect_value(t, after, before + 2)
	roomPermissionsTestAnswer(&state, 2405, {.SpeakInVoice})
	testing.expect_value(t, editor.grantsEveryone, common.RoomPermissions{.SpeakInVoice})
}

// The page also follows what no notice tells it: a role deleted under it, a new session, and
// losing the right to it.
@(test)
testRoomPermissionsPageFollowsRolesAndSessions :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	roomPermissionsTestUseBridge(t)
	state := roomPermissionsTestOpenPage(2406, common.ROOM_PERMISSIONS_DEFAULT)
	defer State_deinit(&state)
	editor := &state.roomEditor

	State_roleDeleted(&state, 2406, ROOM_PERMISSIONS_TEST_ROLE)
	testing.expect_value(t, len(roomPermissionsBridgeTestRequests), 2)
	roomPermissionsTestAnswer(&state, 2406, common.ROOM_PERMISSIONS_DEFAULT)

	// The session drops with a fetch in flight: the next one asks again.
	State_toggleRoomEditorGrant(&state, 0, .SendMessages)
	roomPermissionsTestChanged(&state, 2406)
	State_roomEditorConnectionReset(&state, 2406)
	testing.expect(
		t,
		State_roomGrantsUnanswered(&state, 2406, 2) == 0 && len(editor.error) == 0,
		"expected the request forgotten without an error",
	)
	before := len(roomPermissionsBridgeTestRequests)
	event := ClientTransportRuntimeEvent {
		kind        = .Connected,
		serverID    = 2406,
		userID      = ROOM_PERMISSIONS_TEST_SELF,
		nickname    = strings.clone(state.config.display_name),
		permissions = {.ManageRooms},
	}
	State_applyRuntimeEvent(&state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	testing.expect_value(t, len(roomPermissionsBridgeTestRequests), before + 1)
	roomPermissionsTestAnswer(&state, 2406, {.SpeakInVoice})
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_RELOADED_NOTE)

	// A queued save dies with the session, with an error that says so.
	State_toggleRoomEditorGrant(&state, 0, .SendMessages)
	roomPermissionsTestChanged(&state, 2406)
	State_saveRoomEditorPermissions(&state)
	State_roomEditorConnectionReset(&state, 2406)
	testing.expect(
		t,
		!editor.grantsSaveQueued && len(editor.error) > 0,
		"expected the queued save dropped with an error",
	)

	// ManageRooms taken away: the page is not this account's to use any more.
	updated := ClientTransportRuntimeEvent {
		kind     = .AccountUpdated,
		serverID = 2406,
		userID   = ROOM_PERMISSIONS_TEST_SELF,
		nickname = strings.clone(state.config.display_name),
	}
	State_applyRuntimeEvent(&state, &updated)
	ClientTransportRuntimeEvent_deinit(&updated)
	testing.expect_value(t, editor.mode, RoomEditorMode.Closed)
}

// A protocol error names no request. One about something else must not let a save out before the
// page has heard of a change, nor pass a fetch's answer off as the save's.
@(test)
testRoomPermissionsSurviveAnUnrelatedError :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	roomPermissionsTestUseBridge(t)
	first := common.RoomPermissions{.SendMessages}
	state := roomPermissionsTestOpenPage(2408, first)
	defer State_deinit(&state)
	editor := &state.roomEditor

	// With nothing asked for, an error is nothing to the page.
	roomPermissionsTestError(&state, 2408, "You cannot send messages in this room")
	roomPermissionsTestExpectSent(t, 1, 0)
	testing.expect_value(t, editor.error, "")

	// Another manager's change is being fetched when a chat message is refused. The page asks
	// once more, since the error may have been the fetch's, and Save still waits.
	State_toggleRoomEditorGrant(&state, 0, .SpeakInVoice)
	roomPermissionsTestChanged(&state, 2408)
	roomPermissionsTestError(&state, 2408, "You cannot send messages in this room")
	roomPermissionsTestExpectSent(t, 3, 0)
	State_saveRoomEditorPermissions(&state)
	roomPermissionsTestExpectSent(t, 3, 0)
	testing.expect(t, editor.grantsSaveQueued, "expected the save to wait")
	testing.expect_value(t, editor.error, "")
	theirs := common.RoomPermissions{.AttachFiles}
	roomPermissionsTestAnswer(&state, 2408, theirs)
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_RELOADED_NOTE)
	testing.expect_value(t, editor.grantsEveryone, theirs)
	roomPermissionsTestExpectSent(t, 3, 0)
	// The second fetch's answer says the same.
	roomPermissionsTestAnswer(&state, 2408, theirs)
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_RELOADED_NOTE)
	roomPermissionsTestExpectIdle(t, &state, 2408)

	// The error comes while Save waits: the save follows the first answer, which changed
	// nothing, and the second fetch's answer is not taken for the save's.
	State_toggleRoomEditorGrant(&state, 0, .SpeakInVoice)
	mine := theirs + {.SpeakInVoice}
	roomPermissionsTestChanged(&state, 2408, .Edited)
	State_saveRoomEditorPermissions(&state)
	roomPermissionsTestError(&state, 2408, "Attachment not found")
	testing.expect(t, editor.grantsSaveQueued, "expected the save to go on waiting")
	roomPermissionsTestExpectSent(t, 5, 0)
	roomPermissionsTestAnswer(&state, 2408, theirs)
	roomPermissionsTestExpectSent(t, 6, 1)
	roomPermissionsTestAnswer(&state, 2408, theirs)
	testing.expect_value(t, editor.pending, RoomEditorPending.Permissions)
	testing.expect_value(t, editor.notice, "")
	testing.expect_value(t, editor.grantsEveryone, mine)
	roomPermissionsTestAnswer(&state, 2408, mine)
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_SAVED_NOTE)
	roomPermissionsTestExpectIdle(t, &state, 2408)

	// The same, but the second fetch found another manager's change, which the save on its way
	// replaces: that is said.
	State_toggleRoomEditorGrant(&state, 0, .SendMessages)
	last := mine + {.SendMessages}
	roomPermissionsTestChanged(&state, 2408, .Edited)
	State_saveRoomEditorPermissions(&state)
	roomPermissionsTestError(&state, 2408, "Attachment not found")
	roomPermissionsTestAnswer(&state, 2408, mine)
	testing.expect_value(t, editor.pending, RoomEditorPending.Permissions)
	roomPermissionsTestAnswer(&state, 2408, {.ShareCamera})
	testing.expect_value(t, editor.pending, RoomEditorPending.Permissions)
	testing.expect_value(t, editor.grantsEveryone, last)
	roomPermissionsTestAnswer(&state, 2408, last)
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_SAVED_OVER_NOTE)
	testing.expect_value(t, editor.grantsEveryone, last)

	// The error comes while the save is on its way: it shows as the save's, until the save's
	// answer proves it was not.
	State_toggleRoomEditorGrant(&state, 0, .ShareCamera)
	State_saveRoomEditorPermissions(&state)
	roomPermissionsTestError(&state, 2408, "Attachment not found")
	testing.expect_value(t, editor.error, "Attachment not found")
	testing.expect_value(t, editor.pending, RoomEditorPending.None)
	roomPermissionsTestAnswer(&state, 2408, last + {.ShareCamera})
	testing.expect_value(t, editor.error, "")
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_SAVED_NOTE)
	roomPermissionsTestAnswer(&state, 2408, last + {.ShareCamera})
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_SAVED_NOTE)
	roomPermissionsTestExpectIdle(t, &state, 2408)
}

// Errors that were the page's own: a refused save keeps the unsaved changes and its reason, and
// a server that refuses every fetch is not asked forever.
@(test)
testRoomPermissionsRefusedRequests :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	roomPermissionsTestUseBridge(t)
	saved := common.RoomPermissions{.SendMessages}
	state := roomPermissionsTestOpenPage(2409, saved)
	defer State_deinit(&state)
	editor := &state.roomEditor
	draft := saved + {.SpeakInVoice}

	// Refused: the page looks at the grants again, which did not change.
	State_toggleRoomEditorGrant(&state, 0, .SpeakInVoice)
	State_saveRoomEditorPermissions(&state)
	roomPermissionsTestError(&state, 2409, "Invalid role request")
	roomPermissionsTestExpectSent(t, 3, 1)
	roomPermissionsTestAnswer(&state, 2409, saved)
	testing.expect_value(t, editor.error, "Invalid role request")
	testing.expect_value(t, editor.notice, "")
	testing.expect_value(t, editor.grantsEveryone, draft)
	roomPermissionsTestExpectIdle(t, &state, 2409)

	// Refused after another manager's change: theirs is what the server has.
	State_saveRoomEditorPermissions(&state)
	roomPermissionsTestChanged(&state, 2409)
	roomPermissionsTestError(&state, 2409, "Invalid role request")
	saved = {.AttachFiles}
	roomPermissionsTestAnswer(&state, 2409, saved)
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_RELOADED_NOTE)
	testing.expect_value(t, editor.error, "Invalid role request")
	testing.expect_value(t, editor.grantsEveryone, saved)
	roomPermissionsTestExpectIdle(t, &state, 2409)

	// Every fetch is refused while Save waits: after the second error the page gives up and
	// says why. Save asks again and goes on once there is an answer.
	State_toggleRoomEditorGrant(&state, 0, .SpeakInVoice)
	draft = saved + {.SpeakInVoice}
	roomPermissionsTestChanged(&state, 2409)
	State_saveRoomEditorPermissions(&state)
	requests, saves := roomPermissionsTestSent()
	roomPermissionsTestError(&state, 2409, "Database error")
	roomPermissionsTestExpectSent(t, requests + 1, saves)
	testing.expect(t, editor.grantsSaveQueued, "expected the save to wait for the second try")
	roomPermissionsTestError(&state, 2409, "Database error")
	roomPermissionsTestExpectSent(t, requests + 1, saves)
	testing.expect(
		t,
		!editor.grantsSaveQueued && editor.error == "Database error",
		"expected the save dropped with the reason",
	)
	State_saveRoomEditorPermissions(&state)
	roomPermissionsTestExpectSent(t, requests + 2, saves)
	testing.expect(
		t,
		editor.grantsSaveQueued && len(editor.error) == 0,
		"expected Save to ask for the grants first",
	)
	roomPermissionsTestAnswer(&state, 2409, saved)
	roomPermissionsTestExpectSent(t, requests + 3, saves + 1)
	roomPermissionsTestAnswer(&state, 2409, draft)
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_SAVED_NOTE)
	roomPermissionsTestExpectIdle(t, &state, 2409)

	// A page that never got its grants says why, and still takes them if they come.
	State_forgetRoomGrants(&state, 2409, 2)
	State_openRoomPermissions(&state, 2409, 2)
	roomPermissionsTestError(&state, 2409, "Database error")
	testing.expect_value(t, editor.error, "")
	roomPermissionsTestError(&state, 2409, "Database error")
	testing.expect_value(t, editor.error, "Database error")
	roomPermissionsTestAnswer(&state, 2409, {})
	testing.expect(t, editor.grantsLoaded, "expected the page filled")
	testing.expect_value(t, editor.error, "")
	testing.expect_value(t, editor.notice, "")
}

// Requests for a room's grants come from more places than its open Permissions page. All of
// them are answered alike, so a save waits for all of them.
@(test)
testRoomPermissionsSaveWaitsForEveryFetch :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	roomPermissionsTestUseBridge(t)
	saved := common.RoomPermissions{.SendMessages}
	state := roomPermissionsTestOpenPage(2407, saved)
	defer State_deinit(&state)
	editor := &state.roomEditor

	// The Edit form asks, and so do two notices with no form open. The page opens on the grants
	// this client had, before any of the three answers.
	State_openRoomEditor(&state, 2)
	State_closeRoomEditor(&state)
	roomPermissionsTestChanged(&state, 2407)
	roomPermissionsTestChanged(&state, 2407)
	roomPermissionsTestExpectSent(t, 4, 0)
	testing.expect_value(t, State_roomGrantsUnanswered(&state, 2407, 2), 3)
	State_openRoomPermissions(&state, 2407, 2)
	testing.expect_value(t, editor.grantsEveryone, saved)
	State_toggleRoomEditorGrant(&state, 0, .SpeakInVoice)
	State_saveRoomEditorPermissions(&state)
	// The first two answers are older than the second change.
	roomPermissionsTestAnswer(&state, 2407, saved)
	roomPermissionsTestAnswer(&state, 2407, saved)
	_, saves := roomPermissionsTestSent()
	testing.expect(
		t,
		saves == 0 && editor.grantsSaveQueued,
		"expected the save to wait for the third answer",
	)
	saved = {.AttachFiles}
	roomPermissionsTestAnswer(&state, 2407, saved)
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_RELOADED_NOTE)
	testing.expect_value(t, editor.grantsEveryone, saved)
	testing.expect(t, !editor.grantsSaveQueued, "expected the save dropped")
	// The page's own fetch followed the ones before it.
	roomPermissionsTestExpectSent(t, 5, 0)
	roomPermissionsTestAnswer(&state, 2407, saved)
	roomPermissionsTestExpectIdle(t, &state, 2407)

	// Closed and opened again with a save on its way: its answer fills the new page and is not
	// taken for a save of that page.
	State_toggleRoomEditorGrant(&state, 0, .SpeakInVoice)
	State_saveRoomEditorPermissions(&state)
	State_openRoomPermissions(&state, 2407, 2)
	State_toggleRoomEditorGrant(&state, 0, .ShareScreen)
	State_saveRoomEditorPermissions(&state)
	testing.expect(t, editor.grantsSaveQueued, "expected the second save to wait for the first")
	saved = {.AttachFiles, .SpeakInVoice}
	roomPermissionsTestAnswer(&state, 2407, saved)
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_RELOADED_NOTE)
	testing.expect_value(t, editor.grantsEveryone, saved)
	roomPermissionsTestAnswer(&state, 2407, saved)
	roomPermissionsTestExpectIdle(t, &state, 2407)

	// Answers about another room are not this one's.
	State_toggleRoomEditorGrant(&state, 0, .ShareScreen)
	roomPermissionsTestChanged(&state, 2407, .Edited)
	State_saveRoomEditorPermissions(&state)
	roomPermissionsTestGrants(&state, 2407, 1, {}, nil, nil, {})
	testing.expect(t, editor.grantsSaveQueued, "expected the save to wait for its own room")
	testing.expect_value(t, State_roomGrantsUnanswered(&state, 2407, 2), 1)
}

// "Replaced that" is about something that cannot be undone here, so it stays until the user
// goes on, like the note about dropped changes; a plain "Saved" does not outlive newer grants.
@(test)
testRoomPermissionsNotesThroughAQuietReload :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	roomPermissionsTestUseBridge(t)
	state := roomPermissionsTestOpenPage(2404, {.SendMessages})
	defer State_deinit(&state)
	editor := &state.roomEditor

	State_toggleRoomEditorGrant(&state, 0, .SpeakInVoice)
	State_saveRoomEditorPermissions(&state)
	roomPermissionsTestAnswer(&state, 2404, {.SendMessages, .SpeakInVoice})
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_SAVED_NOTE)
	roomPermissionsTestChanged(&state, 2404)
	roomPermissionsTestAnswer(&state, 2404, {.AttachFiles})
	testing.expect_value(t, editor.notice, "")

	State_toggleRoomEditorGrant(&state, 0, .SpeakInVoice)
	State_saveRoomEditorPermissions(&state)
	roomPermissionsTestChanged(&state, 2404)
	roomPermissionsTestAnswer(&state, 2404, {.AttachFiles, .SpeakInVoice})
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_SAVED_OVER_NOTE)
	// The page's fetch after the save finds a still newer change.
	roomPermissionsTestAnswer(&state, 2404, {.ShareCamera})
	testing.expect_value(t, editor.grantsEveryone, common.RoomPermissions{.ShareCamera})
	testing.expect_value(t, editor.notice, ROOM_PERMISSIONS_SAVED_OVER_NOTE)
	State_toggleRoomEditorGrant(&state, 0, .ShareScreen)
	testing.expect_value(t, editor.notice, "")
}

// EditRoom from a grant goes with the room list, and for a holder of ManageRoomMembers, who
// lists every room, with that list: the Permissions page closes on whichever says so.
@(test)
testRoomPermissionsPageClosesWithTheRoomLists :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	roomPermissionsTestUseBridge(t)
	editor := common.RoomPermissions{.SendMessages, .EditRoom}
	state := roomPermissionsTestState(2405)
	defer State_deinit(&state)
	testApplyNamedRooms(
		&state,
		2405,
		{id = 1, name = "general"},
		{id = 2, name = "stage", myPermissions = editor},
	)
	State_openRoomPermissions(&state, 2405, 2)
	testing.expect_value(t, state.roomEditor.mode, RoomEditorMode.Permissions)
	testApplyNamedRooms(&state, 2405, {id = 1, name = "general"}, {id = 2, name = "stage"})
	testing.expect_value(t, state.roomEditor.mode, RoomEditorMode.Closed)

	adminRooms :: proc(state: ^State, permissions: common.RoomPermissions) {
		event := ClientTransportRuntimeEvent {
			kind     = .AdminRoomsReceived,
			serverID = 2406,
		}
		append(
			&event.adminRooms,
			common.AdminRoomSummary {
				room = {id = 2, name = strings.clone("stage"), myPermissions = permissions},
			},
		)
		State_applyRuntimeEvent(state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	manager := roomPermissionsTestState(2406, {.ManageRoomMembers})
	defer State_deinit(&manager)
	testApplyNamedRooms(
		&manager,
		2406,
		{id = 1, name = "general"},
		{id = 2, name = "stage", myPermissions = editor},
	)
	adminRooms(&manager, editor)
	State_openRoomPermissions(&manager, 2406, 2)
	// Out of the room: the list of every room still has the grant until it is fetched again.
	testApplyNamedRooms(&manager, 2406, {id = 1, name = "general"})
	testing.expect_value(t, manager.roomEditor.mode, RoomEditorMode.Permissions)
	adminRooms(&manager, {.SendMessages})
	testing.expect_value(t, manager.roomEditor.mode, RoomEditorMode.Closed)
}

// The access roles that an Edit form saves are the room's, never those of a copy from before this
// session: the server replaces the whole list, which would undo another manager's change and take
// its members out.
@(test)
testRoomEditorSavesNoOutdatedAccessRoles :: proc(t: ^testing.T) {
	SERVER, ROOM :: 2409, 4
	OTHER_ROLE, THIRD_ROLE :: ROOM_PERMISSIONS_TEST_ROLE + 1, ROOM_PERMISSIONS_TEST_ROLE + 2
	defer free_all(context.temp_allocator)
	testHoldLock(t, &roomAdminSendBridgeTestMutex, testRoomAdminRestore)
	testRoomAdminUseStub()
	roomPermissionsTestUseBridge(t)
	roomAdminSendBridge = roomPermissionsTestCaptureAdminRequest
	state := roomPermissionsTestState(SERVER, {.ManageRooms})
	defer State_deinit(&state)
	editor := &state.roomEditor
	answer :: proc(state: ^State, roles: ..int) {
		roomPermissionsTestGrants(
			state,
			SERVER,
			ROOM,
			common.ROOM_PERMISSIONS_DEFAULT,
			nil,
			roles,
			{.EditRoom},
		)
	}
	rooms :: proc(state: ^State) {
		testApplyNamedRooms(
			state,
			SERVER,
			{id = 1, name = "general"},
			{id = ROOM, name = "crew", access = .Role},
		)
	}
	reconnect :: proc(state: ^State) {
		lost := ClientTransportRuntimeEvent {
			kind     = .Disconnected,
			serverID = SERVER,
			message  = strings.clone("connection lost"),
		}
		State_applyRuntimeEvent(state, &lost)
		ClientTransportRuntimeEvent_deinit(&lost)
		connected := ClientTransportRuntimeEvent {
			kind        = .Connected,
			serverID    = SERVER,
			userID      = ROOM_PERMISSIONS_TEST_SELF,
			nickname    = strings.clone(state.config.display_name),
			permissions = {.ManageRooms},
		}
		State_applyRuntimeEvent(state, &connected)
		ClientTransportRuntimeEvent_deinit(&connected)
		rooms(state)
	}
	saved :: proc(state: ^State) -> []int {
		roomPermissionsTestLastAdminRequest = {}
		State_submitRoomEditor(state)
		request := &roomPermissionsTestLastAdminRequest
		return request.kind == .Edit ? request.accessRoleIDs[:request.accessRoleCount] : nil
	}
	rooms(&state)

	// The form was open once, so the room's grants are kept; then the other manager changes them.
	State_openRoomEditor(&state, ROOM)
	answer(&state, ROOM_PERMISSIONS_TEST_ROLE)
	State_closeRoomEditor(&state)
	reconnect(&state)
	State_openRoomEditor(&state, ROOM)
	assert(
		len(saved(&state)) == 0 && editor.pending == .None,
		"expected no save before the room's roles arrived in this session",
	)
	State_toggleRoomEditorAccessRole(&state, THIRD_ROLE)
	assert(len(editor.accessRoleIDs) == 0, "expected no choice before the roles are shown")
	answer(&state, OTHER_ROLE)
	assert(
		slice.equal(saved(&state), []int{OTHER_ROLE}),
		fmt.tprintf("expected the other manager's role saved, got %v", editor.accessRoleIDs),
	)

	// The same while the form is open. Its save died with the session.
	reconnect(&state)
	assert(editor.mode == .Edit && editor.pending == .None, "expected the form to stay")
	assert(len(saved(&state)) == 0, "expected the open form to wait for the roles as well")
	answer(&state, ROOM_PERMISSIONS_TEST_ROLE)
	assert(
		slice.equal(saved(&state), []int{ROOM_PERMISSIONS_TEST_ROLE}),
		fmt.tprintf("expected the room's role, got %v", editor.accessRoleIDs),
	)

	// An unsaved choice stays when the room is as it was, and goes with a note when it is not.
	editor.pending = .None
	State_toggleRoomEditorAccessRole(&state, THIRD_ROLE)
	reconnect(&state)
	answer(&state, ROOM_PERMISSIONS_TEST_ROLE)
	assert(
		slice.equal(editor.accessRoleIDs[:], []int{ROOM_PERMISSIONS_TEST_ROLE, THIRD_ROLE}),
		fmt.tprintf("expected the choice kept, got %v", editor.accessRoleIDs),
	)
	reconnect(&state)
	answer(&state, OTHER_ROLE)
	assert(
		slice.equal(editor.accessRoleIDs[:], []int{OTHER_ROLE}) &&
		editor.error == ROOM_EDITOR_CHANGED_NOTE,
		fmt.tprintf("expected the room's roles and a note, got %v", editor.accessRoleIDs),
	)

	// The answer never comes, because something was refused: Save asks for it again.
	reconnect(&state)
	roomPermissionsTestError(&state, SERVER, "Database error")
	before, _ := roomPermissionsTestSent()
	assert(len(saved(&state)) == 0, "expected no save without the roles")
	after, _ := roomPermissionsTestSent()
	assert(after == before + 1, "expected the roles asked for again")
	answer(&state, OTHER_ROLE)
	assert(slice.equal(saved(&state), []int{OTHER_ROLE}), "expected the save to work again")
}
