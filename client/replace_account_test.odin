package client

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"
import "ui"
import SDL "vendor:sdl3"
import "vendor:sdl3/ttf"

// The panel that puts somebody's new account in the place of their old one (protocol 62, #467,
// replace_account.odin, view_replace_account.odin): whom it is offered for and to choose from, what
// is asked and when, what it says, and the harness.

REPLACE_TEST_SERVER :: 1941
REPLACE_TEST_SELF :: 3
REPLACE_TEST_BOB :: 9 // The old account
REPLACE_TEST_CAROL :: 11 // Another admin
REPLACE_TEST_BOB2 :: 30 // The new one

// Signed in as the admin alice, with her role list and some accounts.
@(private = "file")
replaceAccountTestState :: proc(isAdmin := true) -> State {
	state := testUpdateStateForServer(testRoomAdminServer(REPLACE_TEST_SERVER))
	testApplyConnectedAs(&state, REPLACE_TEST_SERVER, REPLACE_TEST_SELF, isAdmin)
	testApplyRoles(
		&state,
		REPLACE_TEST_SERVER,
		{"admin", {}},
		{"helpers", {}},
		{"players", {}},
	)
	testApplyUserList(
		&state,
		REPLACE_TEST_SERVER,
		{id = REPLACE_TEST_SELF, nickname = "alice", isOnline = true, isAdmin = isAdmin},
		{id = REPLACE_TEST_BOB, nickname = "bob"},
		{id = REPLACE_TEST_CAROL, nickname = "carol", isAdmin = true},
		{id = 12, nickname = "dave", isBanned = true},
		{id = 20, nickname = "erin"},
		{id = REPLACE_TEST_BOB2, nickname = "bob2", isOnline = true},
	)
	return state
}

@(private = "file")
replaceAccountTestBegin :: proc(t: ^testing.T) {
	testHoldLock(t, &adminSendBridgeTestMutex, testAdminRestore)
	testAdminUseStub()
}

// Decodes payload as the worker does and applies the event.
@(private = "file")
replaceAccountTestReceive :: proc(
	state: ^State,
	messageType: common.MessageType,
	payload: any,
) -> ClientTransportRuntimeEventKind {
	transport := testAdminTransport(REPLACE_TEST_SERVER)
	defer ClientServerTransport_deinit(&transport)
	event := testAdminTranslate(&transport, messageType, payload)
	defer ClientTransportRuntimeEvent_deinit(&event)
	kind := event.kind
	State_applyRuntimeEvent(state, &event)
	return kind
}

// The list, in the temp allocator.
@(private = "file")
replaceAccountTestInts :: proc(values: ..int) -> [dynamic]int {
	list := make([dynamic]int, 0, len(values), context.temp_allocator)
	append(&list, ..values)
	return list
}

// What the server answers about bob and bob2. Everything is in the temp allocator.
@(private = "file")
replaceAccountTestAnswer :: proc(confirmed: bool) -> common.ServerAdminReplacedAccountPayload {
	answer := common.ServerAdminReplacedAccountPayload {
		oldUserId      = REPLACE_TEST_BOB,
		newUserId      = REPLACE_TEST_BOB2,
		confirmed      = confirmed,
		name           = "bob",
		oldName        = "bob (old)",
		roleIds        = replaceAccountTestInts(2, 3),
		roomsAdded     = 2,
		encryptedRooms = make(
			[dynamic]common.AdminReplacedAccountRoom,
			0,
			4,
			context.temp_allocator,
		),
	}
	append(
		&answer.encryptedRooms,
		common.AdminReplacedAccountRoom {
			roomId = 7,
			name = "vault",
			managerIds = replaceAccountTestInts(REPLACE_TEST_SELF),
			youCanAdd = true,
		},
		common.AdminReplacedAccountRoom {
			roomId = 8,
			name = "den",
			managerIds = replaceAccountTestInts(REPLACE_TEST_CAROL, 20),
		},
		common.AdminReplacedAccountRoom{roomId = 10, name = "attic"},
		common.AdminReplacedAccountRoom{roomId = 13, name = "open", membersCanAdd = true},
	)
	return answer
}

@(private = "file")
replaceAccountTestView :: proc(t: ^testing.T, state: ^State) -> ReplaceAccountView {
	view, ok := buildReplaceAccountView(state, REPLACE_TEST_SERVER, REPLACE_TEST_BOB)
	testing.expect(t, ok, "expected the panel open under bob's row")
	return view
}

// "bob2 [online now], erin []"
@(private = "file")
replaceAccountTestChoices :: proc(t: ^testing.T, state: ^State) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for choice in replaceAccountTestView(t, state).choices {
		append(&parts, fmt.tprintf("%s [%s]", choice.label, choice.detail))
	}
	return strings.join(parts[:], ", ", context.temp_allocator)
}

@(private = "file")
replaceAccountTestOpen :: proc(t: ^testing.T, state: ^State) {
	testing.expect(
		t,
		State_openServerSettings(state, REPLACE_TEST_SERVER) &&
		State_openReplaceAccount(state, REPLACE_TEST_SERVER, REPLACE_TEST_BOB),
		"expected the panel to open",
	)
}

@(test)
testReplaceAccountIsOfferedToAdmins :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	replaceAccountTestBegin(t)
	state := replaceAccountTestState()
	defer State_deinit(&state)
	for userID in ([]int{REPLACE_TEST_SELF, REPLACE_TEST_BOB, 11, 12}) {
		controls, _ := buildAdminUserControls(&state, REPLACE_TEST_SERVER, userID)
		offered := controls.newAccount.enabled && !controls.newAccount.hidden
		testing.expectf(
			t,
			offered == (userID != REPLACE_TEST_SELF),
			"expected everybody's row but one's own to have the button, not so for %d",
			userID,
		)
	}
	testing.expect(
		t,
		State_openServerSettings(&state, REPLACE_TEST_SERVER) &&
		!State_openReplaceAccount(&state, REPLACE_TEST_SERVER, REPLACE_TEST_SELF),
		"expected no panel for the account in use",
	)

	// It goes with the admin role.
	replaceAccountTestOpen(t, &state)
	event := ClientTransportRuntimeEvent {
		kind        = .AccountUpdated,
		serverID    = REPLACE_TEST_SERVER,
		nickname    = strings.clone("alice"),
		permissions = common.SERVER_PERMISSIONS_ASSIGNABLE,
	}
	State_applyRuntimeEvent(&state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	testing.expect(
		t,
		state.serverSettings.newAccount.oldUserID == 0,
		"expected the panel closed without the role",
	)
	controls, _ := buildAdminUserControls(&state, REPLACE_TEST_SERVER, REPLACE_TEST_BOB)
	testing.expect(t, controls.newAccount.hidden, "expected no button for a role's holder")
}

@(test)
testReplaceAccountChoices :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	replaceAccountTestBegin(t)
	state := replaceAccountTestState()
	defer State_deinit(&state)
	replaceAccountTestOpen(t, &state)
	testExpectString(
		t,
		replaceAccountTestChoices(t, &state),
		"bob2 [online now], erin []",
		"the newest first, without banned accounts and admins",
	)
	made := make([dynamic]common.AdminNewAccount, context.temp_allocator)
	append(
		&made,
		common.AdminNewAccount{REPLACE_TEST_BOB2, "2027-01-02 10:00:00+00"},
		common.AdminNewAccount{REPLACE_TEST_BOB, "2026-12-30 10:00:00+00"},
	)
	kind := replaceAccountTestReceive(
		&state,
		.ServerAdminNewAccounts,
		common.ServerAdminNewAccountsPayload{accounts = made},
	)
	testing.expect_value(t, kind, ClientTransportRuntimeEventKind.NewAccountsReceived)
	testExpectString(
		t,
		replaceAccountTestChoices(t, &state),
		"bob2 [online now · made 2027-01-02 10:00 UTC], erin []",
		"when it was made, where the server knows it",
	)

	form := &state.serverSettings.newAccount
	append(&form.search, "ER")
	State_replaceAccountSearchChanged(&state)
	testExpectString(t, replaceAccountTestChoices(t, &state), "erin []", "the search")
	append(&form.search, "x")
	testExpectString(
		t,
		replaceAccountTestView(t, &state).emptyNote,
		"No account matches.",
		"no match",
	)

	// For an admin's old account other admins too, as an operator may have made the new one an
	// admin already, and the account in use.
	testing.expect(
		t,
		State_openReplaceAccount(&state, REPLACE_TEST_SERVER, REPLACE_TEST_CAROL),
		"expected the panel under carol's row",
	)
	view, _ := buildReplaceAccountView(&state, REPLACE_TEST_SERVER, REPLACE_TEST_CAROL)
	testing.expect(
		t,
		len(view.choices) == 4 && view.choices[3].label == "alice (you)",
		fmt.tprintf("expected everybody but the banned account, got %v", view.choices),
	)

	// Many accounts come in pages.
	for id in 100 ..< 1100 {
		event := ClientTransportRuntimeEvent {
			kind     = .UserUpdated,
			serverID = REPLACE_TEST_SERVER,
		}
		event.user = {id = id, nickname = fmt.aprintf("user%d", id)}
		State_applyRuntimeEvent(&state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	form.page = 1
	view, _ = buildReplaceAccountView(&state, REPLACE_TEST_SERVER, REPLACE_TEST_CAROL)
	testing.expect(
		t,
		len(view.choices) == REPLACE_ACCOUNT_CHOICES_PAGE_SIZE &&
		view.choices[0].userID == 1099 - REPLACE_ACCOUNT_CHOICES_PAGE_SIZE &&
		view.pager.pageCount == 126,
		fmt.tprintf("expected the second page of 1004 accounts, got %v", view),
	)
}

@(test)
testReplaceAccountIsAskedAboutAndThenReplaced :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	replaceAccountTestBegin(t)
	state := replaceAccountTestState()
	defer State_deinit(&state)
	replaceAccountTestOpen(t, &state)
	request := AdminRequest {
		action    = .ReplaceAccount,
		userID    = REPLACE_TEST_BOB,
		newUserID = REPLACE_TEST_BOB2,
	}

	// Choosing asks, and nothing can be confirmed before the answer.
	testing.expect(t, State_chooseReplaceAccount(&state, REPLACE_TEST_BOB2), "expected it sent")
	testing.expect(t, adminSendBridgeTestLast == request, "expected only a question")
	view := replaceAccountTestView(t, &state)
	testing.expect(
		t,
		view.stage == .Check && !view.canConfirm && view.pending,
		"expected to wait for the answer",
	)
	testExpectString(t, view.status, REPLACE_ACCOUNT_LOOKING_TEXT, "what it waits for")
	testing.expect(
		t,
		!State_confirmReplaceAccount(&state) && adminSendBridgeTestCount == 1,
		"expected no change before the answer",
	)
	// An answer about others, such as one that was asked for before, is not shown here.
	other := replaceAccountTestAnswer(false)
	other.newUserId = 20
	_ = replaceAccountTestReceive(&state, .ServerAdminReplacedAccount, other)
	testing.expect(t, replaceAccountTestView(t, &state).pending, "expected to wait on")

	_ = replaceAccountTestReceive(
		&state,
		.ServerAdminReplacedAccount,
		replaceAccountTestAnswer(false),
	)
	view = replaceAccountTestView(t, &state)
	testing.expect(t, view.canConfirm && len(view.rooms) == 0, "expected the question to confirm")
	testExpectString(t, view.title, "New account of bob", "the title")
	testExpectString(t, view.account, "bob2 · online now", "the account chosen")
	testExpectString(
		t,
		strings.join(view.lines, "|", context.temp_allocator),
		"It will be called bob.|It gets the roles helpers, players.|It comes into 2 rooms.|" +
		"The old account will be banned and is called bob (old) from then on. What it wrote " +
		"stays.|Somebody has to add it to the encrypted rooms vault, den, attic, open " +
		"afterwards. You will see who can.",
		"what would change",
	)
	testExpectString(t, view.adminText, "", "no admin")
	before := replaceAccountTestAnswer(false)
	before.wasBanned = true
	before.inviteCodes = 2
	before.encryptedRooms = nil
	_ = replaceAccountTestReceive(&state, .ServerAdminReplacedAccount, before)
	testExpectString(
		t,
		strings.join(replaceAccountTestView(t, &state).lines[3:], "|", context.temp_allocator),
		"The old account stays banned and is called bob (old) from then on. What it wrote " +
		"stays.|" +
		REPLACE_ACCOUNT_WAS_BANNED_TEXT +
		"|The old account made 2 invite codes that still work. If somebody else had this " +
		"account, revoke them under Invites.",
		"what would change for a banned account with invite codes",
	)

	// A refusal keeps what was asked, and the change can be tried again.
	testing.expect(t, State_confirmReplaceAccount(&state), "expected the change sent")
	request.flag = true
	testing.expect(t, adminSendBridgeTestLast == request, "expected the change")
	testing.expect(t, !State_confirmReplaceAccount(&state), "expected one change at a time")
	State_transportProtocolError(&state, REPLACE_TEST_SERVER, "Unknown user")
	view = replaceAccountTestView(t, &state)
	testing.expect(t, view.canConfirm && view.isError, "expected the refusal shown")
	testExpectString(t, view.status, "Unknown user", "the refusal")
	testing.expect(
		t,
		len(buildServerSettingsView(&state).admin.status) == 0,
		"expected the refusal only in the panel",
	)

	testing.expect(t, State_confirmReplaceAccount(&state), "expected the change sent again")
	done := replaceAccountTestAnswer(true)
	done.becomesAdmin = true
	done.isRestricted = true
	done.restrictedChanged = true
	done.wasBanned = true
	done.inviteCodes = 1
	done.roomsAdded = 1
	done.roleIds = replaceAccountTestInts(2)
	done.failedRoomIds = replaceAccountTestInts(8)
	_ = replaceAccountTestReceive(&state, .ServerAdminReplacedAccount, done)
	view = replaceAccountTestView(t, &state)
	testing.expect(
		t,
		view.stage == .Done && !view.canConfirm && !view.pending && len(view.status) == 0,
		"expected what was done",
	)
	testExpectString(
		t,
		strings.join(view.lines, "|", context.temp_allocator),
		"Done. The new account is called bob.|It got the role helpers.|It came into 1 room.|" +
		"It is restricted, as the old account was.|The old account is called bob (old) and is " +
		"banned. What it wrote is still there.|The old account was banned before, so HayChat does " +
		"not know its encrypted rooms any more. Ask them which they were in.|The old account made " +
		"1 invite code that still works. If somebody else had this account, revoke it under " +
		"Invites.",
		"what was done",
	)
	testExpectString(t, view.adminText, "The new account is an admin now.", "an admin")
	rooms := make([dynamic]string, context.temp_allocator)
	for room in view.rooms {
		append(&rooms, room.add.hidden ? room.text : fmt.tprintf("%s [Add]", room.text))
	}
	testExpectString(
		t,
		strings.join(rooms[:], "|", context.temp_allocator),
		"# vault: you can add them [Add]|# den: carol or erin can add them|" +
		"# attic: nobody is left who can add them|# open: everybody in it can add them",
		"who can add them to the encrypted rooms",
	)
	testing.expect(
		t,
		strings.has_prefix(view.warning, "The old account is out. This encrypted room still"),
		fmt.tprintf("expected the room that still lists bob, got %q", view.warning),
	)

	// "Add" says why it did not work, and can be clicked again.
	State_addReplaceAccountToRoom(&state, 7)
	view = replaceAccountTestView(t, &state)
	testing.expect(
		t,
		view.isError && len(view.status) > 0 && view.rooms[0].add.enabled,
		fmt.tprintf("expected why the room cannot be changed, got %v", view.status),
	)
	State_closeReplaceAccount(&state)
	_, open := buildReplaceAccountView(&state, REPLACE_TEST_SERVER, REPLACE_TEST_BOB)
	testing.expect(t, !open, "expected the panel closed")
}

// Whoever closed Server settings in between still reads in the row that it was done.
@(test)
testReplaceAccountAnswerWithoutItsPanel :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	replaceAccountTestBegin(t)
	state := replaceAccountTestState()
	defer State_deinit(&state)
	replaceAccountTestOpen(t, &state)
	_ = State_chooseReplaceAccount(&state, REPLACE_TEST_BOB2)
	_ = replaceAccountTestReceive(
		&state,
		.ServerAdminReplacedAccount,
		replaceAccountTestAnswer(false),
	)
	_ = State_confirmReplaceAccount(&state)
	State_closeServerSettings(&state)
	_ = State_openServerSettings(&state, REPLACE_TEST_SERVER)
	_ = replaceAccountTestReceive(
		&state,
		.ServerAdminReplacedAccount,
		replaceAccountTestAnswer(true),
	)
	view := buildServerSettingsView(&state).admin
	testExpectString(t, view.status, "The new account of bob is in place", "the row's status")
	testing.expect_value(t, view.statusUserID, REPLACE_TEST_BOB)
}

@(test)
testReplaceAccountBadPayloadsAreRefused :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	state := replaceAccountTestState()
	defer State_deinit(&state)
	same := replaceAccountTestAnswer(true)
	same.oldUserId = same.newUserId
	room := replaceAccountTestAnswer(true)
	room.encryptedRooms[1].roomId = 0
	nobody := make([dynamic]common.AdminNewAccount, 1, context.temp_allocator)
	for bad in ([?]struct {
			messageType: common.MessageType,
			payload:     any,
		} {
			{.ServerAdminReplacedAccount, same},
			{.ServerAdminReplacedAccount, room},
			{.ServerAdminNewAccounts, common.ServerAdminNewAccountsPayload{accounts = nobody}},
		}) {
		kind := replaceAccountTestReceive(&state, bad.messageType, bad.payload)
		testing.expectf(
			t,
			kind != .ReplacedAccount && kind != .NewAccountsReceived,
			"expected %v refused",
			bad.payload,
		)
	}
}

@(private = "file")
ReplaceAccountViewTest :: struct {
	ctx:      ui.Context,
	surface:  ^SDL.Surface,
	renderer: ^SDL.Renderer,
}

@(private = "file")
replaceAccountTestFrame :: proc(test: ^ReplaceAccountViewTest, state: ^State) {
	banner: ConnectionBanner
	ui.beginFrame(&test.ctx)
	viewServerSettings(state, &test.ctx, {0, 0, 1000, 4000}, &banner)
	ui.endFrame(&test.ctx)
	ui.Input_reset(&test.ctx.input)
}

// Clicks the middle of the widget as it is drawn now, without waiting for what is held back.
@(private = "file")
replaceAccountTestClick :: proc(
	t: ^testing.T,
	test: ^ReplaceAccountViewTest,
	state: ^State,
	id: ui.ID,
	loc := #caller_location,
) {
	rect, ok := ui.Automation_findWidget(test.ctx.automation, id)
	if !testing.expect(t, ok, "expected the button in view", loc = loc) {
		return
	}
	at := ui.rectCentre(rect)
	for down in ([2]bool{true, false}) {
		event: SDL.Event
		event.button = SDL.MouseButtonEvent {
			type   = down ? .MOUSE_BUTTON_DOWN : .MOUSE_BUTTON_UP,
			button = SDL.BUTTON_LEFT,
			down   = down,
			clicks = 1,
			x      = at.x,
			y      = at.y,
		}
		_ = ui.handleEvent(&test.ctx, &event)
		replaceAccountTestFrame(test, state)
	}
	replaceAccountTestFrame(test, state)
}

@(private = "file")
replaceAccountTestShows :: proc(test: ^ReplaceAccountViewTest, text: string) -> bool {
	for drawn in test.ctx.automation.texts {
		if strings.contains(ui.Automation_text(test.ctx.automation, drawn), text) {
			return true
		}
	}
	return false
}

// The whole way with the mouse. "Replace account" appears where the account was clicked, and
// takes no click that was meant for the list.
@(test)
testReplaceAccountPanelByMouse :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	replaceAccountTestBegin(t)
	state := replaceAccountTestState()
	defer State_deinit(&state)
	testing.expect(
		t,
		State_openServerSettings(&state, REPLACE_TEST_SERVER),
		"expected the settings open",
	)
	assert(ttf.Init(), "expected SDL_ttf")
	defer ttf.Quit()
	test: ReplaceAccountViewTest
	test.surface = SDL.CreateSurface(1000, 4000, .RGBA32)
	defer SDL.DestroySurface(test.surface)
	test.renderer = SDL.CreateSoftwareRenderer(test.surface)
	assert(test.renderer != nil, "expected a software renderer")
	defer SDL.DestroyRenderer(test.renderer)
	fonts := ui.FontData{FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}
	assert(ui.init(&test.ctx, nil, test.renderer, fonts), "expected the UI context")
	defer ui.destroy(&test.ctx)
	ui.enableAutomation(&test.ctx)
	ui.Automation_holdClock(test.ctx.automation)
	test.ctx.input.mouseInWindow = true
	replaceAccountTestFrame(&test, &state)
	replaceAccountTestFrame(&test, &state)

	SERVER, BOB, BOB2 :: REPLACE_TEST_SERVER, REPLACE_TEST_BOB, REPLACE_TEST_BOB2
	rowButton := ui.idOf("admin-member-new-account", SERVER, BOB)
	replaceAccountTestClick(t, &test, &state, rowButton)
	choiceID := ui.idOf("admin-new-account-choice", SERVER, BOB, BOB2)
	replaceAccountTestClick(t, &test, &state, choiceID)
	testing.expect(t, replaceAccountTestShows(&test, REPLACE_ACCOUNT_LOOKING_TEXT), "expected to wait")
	_ = replaceAccountTestReceive(
		&state,
		.ServerAdminReplacedAccount,
		replaceAccountTestAnswer(false),
	)
	replaceAccountTestFrame(&test, &state)
	replaceAccountTestFrame(&test, &state)
	testing.expect(
		t,
		replaceAccountTestShows(&test, "It gets the roles helpers, players.") &&
		replaceAccountTestShows(&test, "Only do this if you have seen or heard"),
		"expected what would change and the sentence about the call",
	)

	confirmID := ui.idOf("admin-new-account-confirm", SERVER, BOB)
	replaceAccountTestClick(t, &test, &state, confirmID)
	testing.expect(
		t,
		!adminSendBridgeTestLast.flag && adminSendBridgeTestCount == 1,
		"expected a click that came at once ignored",
	)
	ui.Automation_advanceClock(test.ctx.automation, ui.GUARD_MS * 2)
	replaceAccountTestFrame(&test, &state)
	replaceAccountTestClick(t, &test, &state, confirmID)
	testing.expect(
		t,
		adminSendBridgeTestLast.flag && adminSendBridgeTestCount == 2,
		"expected the change sent",
	)
	_ = replaceAccountTestReceive(
		&state,
		.ServerAdminReplacedAccount,
		replaceAccountTestAnswer(true),
	)
	replaceAccountTestFrame(&test, &state)
	replaceAccountTestFrame(&test, &state)
	testing.expect(
		t,
		replaceAccountTestShows(&test, "Done. The new account is called bob.") &&
		replaceAccountTestShows(&test, "# den: carol or erin can add them"),
		"expected what was done",
	)
	_, canAdd := ui.Automation_findWidget(
		test.ctx.automation,
		ui.idOf("admin-new-account-add", SERVER, BOB, 7),
	)
	testing.expect(t, canAdd, "expected Add for the room that alice manages")
	replaceAccountTestClick(t, &test, &state, ui.idOf("admin-new-account-close", SERVER, BOB))
	testing.expect(t, state.serverSettings.newAccount.oldUserID == 0, "expected it closed")
}

@(test)
testHeadlessReplaceAccount :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	replaceAccountTestBegin(t)
	builder := strings.builder_make()
	harness := testHeadlessHarness(&builder, REPLACE_TEST_SERVER)
	defer testHeadlessHarnessDeinit(&harness, &builder)
	testApplyConnectedAs(&harness.state, REPLACE_TEST_SERVER, REPLACE_TEST_SELF, true)

	OK :: `{"ok":true,"cmd":"admin-replace-account","serverID":1941}`
	USAGE ::
		`{"ok":false,"cmd":"admin-replace-account","error":"usage: admin-replace-account ` +
		`OLD_USER_ID NEW_USER_ID [confirm]"}`
	for command in ([?]struct {
			line, output: string,
			expected:     AdminRequest,
		} {
			{
				"admin-replace-account 9 30",
				OK,
				{action = .ReplaceAccount, userID = 9, newUserID = 30},
			},
			{
				"admin-replace-account 9 30 confirm",
				OK,
				{action = .ReplaceAccount, userID = 9, newUserID = 30, flag = true},
			},
			{"admin-replace-account 9 30 yes", USAGE, {}},
			{"admin-replace-account bob 30", USAGE, {}},
			{
				"admin-replace-account 9 9",
				`{"ok":false,"cmd":"admin-replace-account","error":"This is one account. ` +
				`Choose the new account of the same person."}`,
				{},
			},
		}) {
		adminSendBridgeTestLast = {}
		headlessHandleLine(&harness, command.line)
		testExpectString(
			t,
			testHeadlessTakeOutput(&builder),
			fmt.tprintf("%s\n", command.output),
			command.line,
		)
		testing.expectf(
			t,
			adminSendBridgeTestLast == command.expected,
			"expected %q to send %v, got %v",
			command.line,
			command.expected,
			adminSendBridgeTestLast,
		)
	}

	event := ClientTransportRuntimeEvent {
		kind            = .ReplacedAccount,
		serverID        = REPLACE_TEST_SERVER,
		replacedAccount = replaceAccountTestAnswer(true),
	}
	resize(&event.replacedAccount.encryptedRooms, 1)
	line, kind, ok := headlessRenderModerationEvent(&event, context.temp_allocator)
	testing.expect(t, ok && kind == .AdminReplacedAccount, "expected the event's line")
	testExpectString(
		t,
		line,
		`{"event":"admin_replaced_account","serverID":1941,"oldID":9,"newID":30,` +
		`"confirmed":true,"name":"bob","oldName":"bob (old)","roleIDs":[2,3],` +
		`"becomesAdmin":false,"restricted":false,"restrictedChanged":false,"roomsAdded":2,` +
		`"wasBanned":false,"inviteCodes":0,` +
		`"encryptedRooms":[{"roomID":7,"name":"vault","managerIDs":[3],"membersCanAdd":false,` +
		`"youCanAdd":true}],"failedRoomIDs":[]}`,
		"admin_replaced_account",
	)
	list := ClientTransportRuntimeEvent {
		kind     = .NewAccountsReceived,
		serverID = REPLACE_TEST_SERVER,
	}
	list.newAccounts = make([dynamic]common.AdminNewAccount, 0, 1, context.temp_allocator)
	append(&list.newAccounts, common.AdminNewAccount{30, "2027-01-02 10:00:00+00"})
	line, kind, ok = headlessRenderModerationEvent(&list, context.temp_allocator)
	testing.expect(t, ok && kind == .AdminNewAccounts, "expected the event's line")
	testExpectString(
		t,
		line,
		`{"event":"admin_new_accounts","serverID":1941,"accounts":[{"userID":30,` +
		`"createdAt":"2027-01-02 10:00:00+00"}]}`,
		"admin_new_accounts",
	)
}
