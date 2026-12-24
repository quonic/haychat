package server

import "../common"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:testing"

// #304: what somebody types as a name is refused with a sentence when it is not what it looks
// like, and never reaches the database.
@(test)
testMainRouterRefusesUnclearNames :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := routerAdminTestClients()
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])
	peers := [?]RouterTestPeer{{1, &clients[0].transport}, {2, &clients[1].transport}}

	names := [?][2]string {
		{"ali\u200bce", common.NAME_HIDDEN_MESSAGE},
		{"ali\u202ece", common.NAME_HIDDEN_MESSAGE},
		// Room and role names are compared letter by letter: these would be second ones.
		{"gen\u200ceral", common.NAME_HIDDEN_MESSAGE},
		{"admin\ufe0f", common.NAME_HIDDEN_MESSAGE},
		{"admin\u20e3", common.NAME_HIDDEN_MESSAGE},
		{"admin🏽", common.NAME_HIDDEN_MESSAGE},
		{"ali\nce", common.NAME_HIDDEN_MESSAGE},
		{"ali\xffce", common.NAME_HIDDEN_MESSAGE},
		{"a\u0301\u0301\u0301\u0301\u0301lice", common.NAME_HIDDEN_MESSAGE},
		{"ali  ce", common.NAME_SPACES_MESSAGE},
		{" alice", common.NAME_SPACES_MESSAGE},
		{"alice\u3000", common.NAME_SPACES_MESSAGE},
	}
	for name in names {
		requests := [?]struct {
			messageType: common.MessageType,
			payload:     any,
		} {
			{
				.ClientAdminRenameUser,
				common.ClientAdminRenameUserPayload {
					userId = ROUTER_ADMIN_TEST_TARGET,
					nickname = name[0],
				},
			},
			{
				.ClientAdminSaveRole,
				common.ClientAdminSaveRolePayload{name = name[0], permissions = {.ManageRooms}},
			},
			{
				.ClientCreateRoom,
				common.ClientCreateRoomPayload {
					name = name[0],
					roomType = .Chat,
					access = .Public,
					historyVisibility = .Full,
				},
			},
			{
				.ClientEditRoom,
				common.ClientEditRoomPayload {
					roomId = 5,
					name = name[0],
					roomType = .Chat,
					access = .Public,
				},
			},
		}
		for request in requests {
			routerTestSendSealed(
				&h,
				&clients[0].transport,
				1,
				request.messageType,
				request.payload,
			)
			routerTestExpectProtocolError(&h, peers[:], name[1])
			routerTestExpectNoDatabaseQuery(
				&h,
				fmt.tprintf("expected %v of %q refused", request.messageType, name[0]),
			)
		}
	}

	// Two characters of three bytes each: the database would refuse them as an error.
	routerTestSendSealed(
		&h,
		&clients[0].transport,
		1,
		.ClientAdminRenameUser,
		common.ClientAdminRenameUserPayload{userId = ROUTER_ADMIN_TEST_TARGET, nickname = "李明"},
	)
	routerTestExpectProtocolError(&h, peers[:], ADMIN_INVALID_REQUEST_MESSAGE)
	routerTestExpectNoDatabaseQuery(&h, "expected a name of two characters refused")
}

// #304: a description, a note and a decision's reason are cleaned, never refused. The other
// reasons are in the tests of their requests.
@(test)
testMainRouterCleansDescriptionsAndNotes :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := routerAdminTestClients()
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])

	SENT :: " by\u200b the \u202esea\u202c "
	KEPT :: "by the sea"
	requests := [?]struct {
		messageType: common.MessageType,
		payload:     any,
	} {
		{
			.ClientCreateRoom,
			common.ClientCreateRoomPayload {
				name = "beach",
				description = SENT,
				roomType = .Chat,
				access = .Public,
				historyVisibility = .Full,
			},
		},
		{
			.ClientEditRoom,
			common.ClientEditRoomPayload {
				roomId = 5,
				name = "beach",
				description = SENT,
				roomType = .Chat,
				access = .Public,
			},
		},
		{.ClientCreateInvite, common.ClientCreateInvitePayload{note = SENT}},
		{.ClientDecideRegistration, common.ClientDecideRegistrationPayload{id = 9, reason = SENT}},
	}
	for request in requests {
		routerTestSendSealed(&h, &clients[0].transport, 1, request.messageType, request.payload)
		query := routerPollDatabaseQuery(&h)
		defer IPC__database_query_request_deinit(query.request)
		kept := ""
		#partial switch database in query.request {
		case common.DatabaseCreateRoomRequest:
			kept = database.description
		case common.DatabaseEditRoomRequest:
			kept = database.description
		case common.DatabaseInviteRequest:
			kept = database.note
		case common.DatabaseRegistrationRequestsRequest:
			kept = database.reason
		}
		assert(
			kept == KEPT,
			fmt.tprintf("expected %v to keep %q, got %q", request.messageType, KEPT, kept),
		)
	}
}

// #304: a byte that is not UTF-8 becomes three when a text is cleaned, so a description of them
// could pass its limit: it is refused, and one that is as long as the limit is kept.
@(test)
testMainRouterRefusesDescriptionsThatAreNotUTF8 :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := routerAdminTestClients()
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])
	peers := [?]RouterTestPeer{{1, &clients[0].transport}, {2, &clients[1].transport}}

	create := common.ClientCreateRoomPayload {
		name              = "beach",
		roomType          = .Chat,
		access            = .Public,
		historyVisibility = .Full,
	}
	edit := common.ClientEditRoomPayload {
		roomId   = 5,
		name     = "beach",
		roomType = .Chat,
		access   = .Public,
	}
	create.description = strings.repeat(
		"\xff",
		common.ROOM_DESCRIPTION_MAX_BYTES,
		context.temp_allocator,
	)
	edit.description = "by the sea\xe2\x80"
	routerTestSendSealed(&h, &clients[0].transport, 1, .ClientCreateRoom, create)
	routerTestExpectProtocolError(&h, peers[:], "Invalid room metadata")
	routerTestSendSealed(&h, &clients[0].transport, 1, .ClientEditRoom, edit)
	routerTestExpectProtocolError(&h, peers[:], "Invalid room edit")
	routerTestExpectNoDatabaseQuery(&h, "expected both descriptions refused")

	create.description = strings.repeat(
		"é",
		common.ROOM_DESCRIPTION_MAX_BYTES / 2,
		context.temp_allocator,
	)
	routerTestSendSealed(&h, &clients[0].transport, 1, .ClientCreateRoom, create)
	query := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(query.request)
	kept := query.request.(common.DatabaseCreateRoomRequest)
	assert(kept.description == create.description, "expected the longest description kept")
}

// #333: a name from right to left keeps its place in the server's sentences.
@(test)
testNamesInTheServersSentences :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	expect :: proc(t: ^testing.T, message, expected: string) {
		testing.expect_value(t, message, expected)
		delete(message)
	}
	ISOLATED :: "\u2068אבי\u2069"
	request := PendingDBRequest {
		adminAction = .Rename,
	}
	account := common.DatabaseAdminUserResult {
		user = {nickname = "אבי"},
		previousNickname = "bob",
	}
	message := MainRouterState_adminSuccessMessage(request, account, false)
	expect(t, message, "Renamed bob to " + ISOLATED)
	// The same name, now locked: nothing was renamed.
	account.previousNickname = "אבי"
	account.nicknameLocked = true
	message = MainRouterState_adminSuccessMessage(request, account, false)
	expect(t, message, "The name " + ISOLATED + " is locked")
	account.user.nickname = "bob"
	message = MainRouterState_adminSuccessMessage(request, account, false)
	expect(t, message, "Renamed " + ISOLATED + " to bob; the name is locked")

	request.adminAction = .SaveRole
	role := common.DatabaseRoleResult {
		changed = true,
		role = {name = "אבי"},
	}
	expect(t, MainRouterState_roleSuccessMessage(request, role), "Created the role " + ISOLATED)
}
