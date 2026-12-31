package client

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"
import "ui"
import SDL "vendor:sdl3"
import "vendor:sdl3/ttf"

// Settings → Devices and the notice about this account's computers (#86 MD5, view_devices.odin,
// devices_window.odin) as they are drawn and clicked. On SDL's software renderer: no window and no
// video driver. Nothing is connected, so nothing is sent.

@(private = "file")
SERVER :: 1201
@(private = "file")
SELF :: 1

DevicesViewTest :: struct {
	surface:  ^SDL.Surface,
	renderer: ^SDL.Renderer,
	ctx:      ui.Context,
	state:    State,
	account:  TestDeviceAccount,
	// Drawn instead of state, if it is set, and with stripRoomID that room's strip about a lost
	// computer instead of the notice.
	other:       ^State,
	stripRoomID: int,
	stripW:      f32, // how wide that is, 0 for the whole window
}

// An account with one computer and its first list.
DevicesViewTest_init :: proc(test: ^DevicesViewTest) {
	servers := make([dynamic]Server, 0, 1, context.temp_allocator)
	append(&servers, testDirectServer(SERVER))
	test.state = testStateWithServers(servers)
	delete(test.state.keyStoreDir)
	test.state.keyStoreDir = ""
	test.account = testDeviceAccountOf(&test.state, SELF)
	DevicesViewTest_learn(test, 1_000)
	Config_knowDevice(&test.state.config, test.account.first.key)
	// What HayChat says of the passphrase has tests of its own (view_account_passphrase_test.odin).
	test.state.config.passphrase_ask_after = max(i64)

	assert(ttf.Init(), "expected SDL_ttf")
	test.surface = SDL.CreateSurface(1280, 900, .RGBA32)
	test.renderer = SDL.CreateSoftwareRenderer(test.surface)
	assert(test.renderer != nil, "expected a software renderer")
	fonts := ui.FontData{FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}
	assert(ui.init(&test.ctx, nil, test.renderer, fonts), "expected the UI context")
	ui.enableAutomation(&test.ctx)
	ui.Automation_holdClock(test.ctx.automation)
	test.ctx.input.mouseInWindow = true
}

// The account's devices as they are in test.account now, from another computer.
DevicesViewTest_learn :: proc(test: ^DevicesViewTest, now: u64) {
	lists := [1][]u8{TestDeviceAccount_list(test.account, now)}
	learned, ok := Config_learnDeviceLists(&test.state.config, lists[:], now)
	assert(ok && learned.changed, "expected the list in the config")
}

// The devices of this profile, to go on from.
DevicesViewTest_follow :: proc(test: ^DevicesViewTest) {
	clear(&test.account.devices)
	append(&test.account.devices, ..State_ownDeviceLists(&test.state).devices[:])
}

DevicesViewTest_destroy :: proc(test: ^DevicesViewTest) {
	State_deinit(&test.state)
	ui.destroy(&test.ctx)
	SDL.DestroyRenderer(test.renderer)
	SDL.DestroySurface(test.surface)
	ttf.Quit()
	free_all(context.temp_allocator)
}

DevicesViewTest_frame :: proc(test: ^DevicesViewTest) {
	state := test.other != nil ? test.other : &test.state
	ui.beginFrame(&test.ctx)
	area := ui.Rect{0, 0, 1280, 900}
	if State_isDeleted(state) {
		viewDeleted(state, &test.ctx, area)
	} else if state.settingsOpen {
		viewDevices(state, &test.ctx, {432, 100, 480, 700})
	} else if test.stripRoomID != 0 {
		serverID := state.selected_server_id
		area.w = test.stripW > 0 ? test.stripW : area.w
		viewRoomLostStrip(state, &test.ctx, &area, serverID, test.stripRoomID)
	} else {
		viewOwnDeviceNotice(state, &test.ctx, &area)
	}
	ui.endFrame(&test.ctx)
	ui.Input_reset(&test.ctx.input)
}

// Draws until what is held back takes a click (ui/guard.odin).
DevicesViewTest_settle :: proc(test: ^DevicesViewTest) {
	DevicesViewTest_frame(test)
	ui.Automation_advanceClock(test.ctx.automation, ui.GUARD_MS)
	DevicesViewTest_frame(test)
}

DevicesViewTest_click :: proc(
	t: ^testing.T,
	test: ^DevicesViewTest,
	id: ui.ID,
	loc := #caller_location,
) {
	DevicesViewTest_settle(test)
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
		DevicesViewTest_frame(test)
	}
	DevicesViewTest_frame(test)
}

@(private = "file")
noticeButton :: proc(answer: OwnDeviceAnswer) -> ui.ID {
	return ui.idOf("device-notice", int(answer))
}

DevicesViewTest_shows :: proc(test: ^DevicesViewTest, text: string) -> bool {
	for drawn in test.ctx.automation.texts {
		if strings.contains(ui.Automation_text(test.ctx.automation, drawn), text) {
			return true
		}
	}
	return false
}

@(private = "file")
isRemoved :: proc(state: ^State, deviceKey: common.DevicePublicKeyBytes) -> bool {
	for device in State_ownDeviceLists(state).devices {
		if device.deviceKey == deviceKey {
			return device.removedAt != 0
		}
	}
	return false
}

// The list has every computer with what is known of it. A name stays on this computer, and a
// removal goes through a page that says what it does not do.
@(test)
testDevicesListNamesAndRemoves :: proc(t: ^testing.T) {
	test: DevicesViewTest
	DevicesViewTest_init(&test)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	State_openDevices(state)
	DevicesViewTest_settle(&test)
	testing.expect(t, DevicesViewTest_shows(&test, THIS_DEVICE_NAME), "expected this computer")
	_, hasRemove := ui.Automation_findWidget(test.ctx.automation, ui.idOf("devices-remove", 0))
	testing.expect(t, !hasRemove, "expected no way to remove the only computer")

	old := TestDeviceAccount_add(&test.account, 86_400)
	desk := TestDeviceAccount_add(&test.account, 2 * 86_400)
	DevicesViewTest_learn(&test, 2 * 86_400)
	Config_knowDevice(&state.config, old.key)
	Config_knowDevice(&state.config, desk.key)
	today := int(e2eeNowUnix() / DEVICE_DAY_SECONDS)
	State_receiveAccountDevices(
		state,
		SERVER,
		{
			{deviceKey = desk.key, lastSeenDay = today, isOnline = true},
			{deviceKey = old.key, lastSeenDay = today - DEVICE_UNUSED_DAYS},
		},
	)
	rows := buildDeviceRows(state)
	testing.expect_value(t, len(rows), 3)
	testing.expect(t, rows[0].isThis && rows[1].deviceKey == old.key, "expected this one first")
	testing.expect_value(t, rows[0].about, THIS_DEVICE_SYSTEM + " · added on 1970-01-01")
	lastDay := messageDeviceDate(u64(today - DEVICE_UNUSED_DAYS) * DEVICE_DAY_SECONDS)
	testing.expect_value(
		t,
		rows[1].about,
		fmt.tprintf("added on 1970-01-02 · last seen on %s", lastDay),
	)
	testing.expect(t, len(rows[1].hint) > 0, "expected a hint about the unused one")
	testing.expect_value(t, rows[2].about, "added on 1970-01-03 · online now")
	testing.expect_value(t, rows[2].hint, "")

	// A server can say any day.
	for day in ([?]int{min(int), max(int)}) {
		State_receiveAccountDevices(state, SERVER, {{deviceKey = old.key, lastSeenDay = day}})
		lastDay = messageDeviceDate(u64(today) * DEVICE_DAY_SECONDS)
		seen := day > 0 ? fmt.tprintf(" · last seen on %s", lastDay) : ""
		rows = buildDeviceRows(state)
		testing.expect_value(t, rows[1].about, fmt.tprintf("added on 1970-01-02%s", seen))
	}

	DevicesViewTest_click(t, &test, ui.idOf("devices-rename", 2))
	append(&state.devices.name, "Desk\n")
	DevicesViewTest_click(t, &test, ui.idOf("devices-name-save"))
	testing.expect_value(t, State_deviceTitle(state, desk.key), "Desk")
	testing.expect_value(t, state.devices.page, DevicesPage.List)

	DevicesViewTest_click(t, &test, ui.idOf("devices-remove", 2))
	DevicesViewTest_settle(&test)
	testing.expect(t, DevicesViewTest_shows(&test, "Remove Desk?"), "expected the page")
	DevicesViewTest_click(t, &test, ui.idOf("remove-unused"))
	testing.expect(
		t,
		DevicesViewTest_shows(&test, "It keeps what it already has"),
		"expected the page to say what a removal does not do",
	)
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-cancel"))
	testing.expect(t, !isRemoved(state, desk.key), "expected nothing removed")
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove", 2))
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	testing.expect(t, !isRemoved(state, desk.key), "expected nothing before the answer")
	testing.expect_value(t, state.devices.problem, DEVICE_REMOVAL_UNANSWERED_TEXT)
	DevicesViewTest_click(t, &test, ui.idOf("remove-unused"))
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	testing.expect(t, isRemoved(state, desk.key), "expected the computer removed")
	testing.expect_value(t, state.devices.done, DEVICES_REMOVED_TEXT)
	testing.expect(t, DevicesViewTest_shows(&test, "It is removed."), "expected it said")
	testing.expect_value(t, len(buildDeviceRows(state)), 2)
	testing.expect_value(t, len(state.config.older_encryption_keys), 1)

	// Another computer removes it while the page is open: that is what the user wanted.
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove", 1))
	testing.expect(t, state.devices.device == old.key, "expected the page of the old one")
	DevicesViewTest_click(t, &test, ui.idOf("remove-unused"))
	DevicesViewTest_follow(&test)
	TestDeviceAccount_remove(&test.account, old, deviceNow())
	DevicesViewTest_learn(&test, deviceNow())
	keys := len(state.config.older_encryption_keys)
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	testing.expect_value(t, state.devices.done, DEVICES_REMOVED_TEXT)
	testing.expect_value(t, state.devices.problem, "")
	testing.expect_value(t, len(state.config.older_encryption_keys), keys)
}

// A computer that somebody else added is asked about until there is an answer.
@(test)
testAnAddedDeviceIsAskedAbout :: proc(t: ^testing.T) {
	test: DevicesViewTest
	DevicesViewTest_init(&test)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.None)

	mine := TestDeviceAccount_add(&test.account, 1_800_000_000)
	DevicesViewTest_learn(&test, 1_800_000_000)
	notice := State_ownDeviceNotice(state)
	testing.expect_value(t, notice.kind, OwnDeviceNoticeKind.Added)
	testing.expect(t, strings.contains(notice.text, "2027-01-15 08:00"), notice.text)
	DevicesViewTest_click(t, &test, noticeButton(.ItWasMe))
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.None)
	testing.expect(t, !isRemoved(state, mine.key), "expected it to stay")

	stranger := TestDeviceAccount_add(&test.account, 1_800_000_100)
	DevicesViewTest_learn(&test, 1_800_000_100)
	DevicesViewTest_click(t, &test, noticeButton(.RemoveIt))
	testing.expect(t, state.settingsOpen, "expected the page that asks")
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	testing.expect(t, isRemoved(state, stranger.key), "expected it removed")
	// It was somebody else's, so that is what the page took it for.
	_, isLost := State_lostDevice(state, stranger.key)
	testing.expect(t, isLost, "expected it called lost")
	notice = State_ownDeviceNotice(state)
	testing.expect_value(t, notice.kind, OwnDeviceNoticeKind.Protect)
	testing.expect(t, notice.stays, "expected a passphrase that cannot be put off")
}

// A copy that became a device by itself says so once. The other one goes when nobody has it.
@(test)
testACopySaysWhatItBecame :: proc(t: ^testing.T) {
	test: DevicesViewTest
	DevicesViewTest_init(&test)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	original := test.account.first.key
	assert(State_becomeDevice(state, byItself = true) == .Done, "expected a device")
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.BecameDevice)
	DevicesViewTest_click(t, &test, noticeButton(.OtherIsGone))
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.None)
	testing.expect_value(t, state.devices.page, DevicesPage.Remove)
	testing.expect(t, state.devices.device == original, "expected the other one")
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	testing.expect(t, isRemoved(state, original), "expected the other one removed")
}

// Is HayChat also running on another computer? Both answers end the question.
@(test)
testTheCopyQuestionInTheWindow :: proc(t: ^testing.T) {
	test: DevicesViewTest
	DevicesViewTest_init(&test)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	state.ownDevices.copyServerID = SERVER
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.Copy)
	DevicesViewTest_click(t, &test, noticeButton(.No))
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.None)
	testing.expect(t, !state.config.device.isSet, "expected it to stay the device it is")

	state.ownDevices.copyServerID = SERVER
	DevicesViewTest_click(t, &test, noticeButton(.Yes))
	testing.expect(t, state.config.device.isSet, "expected a device of its own")
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.None)
}

// With five computers the user picks the one that goes, for a copy that needs a place as well as
// for a computer that came to the list as the sixth.
@(test)
testTheUserPicksTheComputerThatGoes :: proc(t: ^testing.T) {
	test: DevicesViewTest
	DevicesViewTest_init(&test)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	others: [4]TestDevice
	for &device, index in others {
		device = TestDeviceAccount_add(&test.account, 2_000 + u64(index))
		Config_knowDevice(&state.config, device.key)
	}
	DevicesViewTest_learn(&test, 2_010)
	name :: "MY OLD LAPTOP FROM THE OFFICE, THE BLACK ONE WITH A STICKER, 2"
	assert(State_nameDevice(state, others[2].key, name), "expected a name")

	state.ownDevices.copyServerID = SERVER
	DevicesViewTest_click(t, &test, noticeButton(.Yes))
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.WhichGoes)
	DevicesViewTest_settle(&test)
	testing.expect(t, DevicesViewTest_shows(&test, name), "expected the computers")
	// All of the name is there to read, in a second line.
	short, _ := ui.Automation_findWidget(test.ctx.automation, ui.idOf("devices-choose", 2))
	long, _ := ui.Automation_findWidget(test.ctx.automation, ui.idOf("devices-choose", 3))
	testing.expect_value(t, long.h, short.h + ui.lineHeight(&test.ctx))
	DevicesViewTest_click(t, &test, ui.idOf("devices-choose-confirm"))
	testing.expect(t, !state.config.device.isSet, "expected nothing before one is picked")
	DevicesViewTest_click(t, &test, ui.idOf("devices-choose", 3))
	DevicesViewTest_click(t, &test, ui.idOf("devices-choose-confirm"))
	testing.expect(t, state.config.device.isSet, "expected a device of its own")
	testing.expect(t, isRemoved(state, others[2].key), "expected the picked one removed")
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.None)

	// Five others that were there first.
	DevicesViewTest_follow(&test)
	early := testDevice()
	assert(common.addDevice(&test.account.devices, early.key, 1_500) != .None, "expected no room")
	inject := common.DeviceEntry {
		deviceKey = early.key,
		addedAt   = 1_500,
	}
	position := 0
	for &device in test.account.devices {
		position += string(device.deviceKey[:]) < string(inject.deviceKey[:]) ? 1 : 0
	}
	inject_at(&test.account.devices, position, inject)
	DevicesViewTest_learn(&test, 3_000)
	testing.expect_value(t, State_ownDeviceStanding(state), OwnDeviceStanding.NoRoom)
	State_devicesShown(state)
	DevicesViewTest_click(t, &test, ui.idOf("devices-choose", 1))
	chosen, _ := state.devices.chosen.?
	DevicesViewTest_click(t, &test, ui.idOf("devices-choose-confirm"))
	testing.expect(t, isRemoved(state, chosen), "expected the picked one removed")
	testing.expect_value(t, State_ownDeviceStanding(state), OwnDeviceStanding.Active)
}

// A copy that waits for the answer becomes a device as soon as another computer made room.
@(test)
testACopyTakesAPlaceThatWasMade :: proc(t: ^testing.T) {
	test: DevicesViewTest
	DevicesViewTest_init(&test)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	last: TestDevice
	for index in 0 ..< u64(4) {
		last = TestDeviceAccount_add(&test.account, 2_000 + index)
	}
	DevicesViewTest_learn(&test, 2_010)
	state.ownDevices.choosing = true
	State_ownDevicesTick(state)
	testing.expect(t, state.ownDevices.choosing, "expected it to wait")
	TestDeviceAccount_remove(&test.account, last, 2_020)
	DevicesViewTest_learn(&test, 2_020)
	testing.expect(t, State_ownDevicesTick(state), "expected a change")
	testing.expect(t, state.config.device.isSet, "expected a device of its own")
	testing.expect(t, !state.ownDevices.choosing, "expected no question left")
}

// A computer that was removed says so. The way back without another computer is there only when
// nobody is left on the list.
@(test)
testARemovedComputerSaysSo :: proc(t: ^testing.T) {
	test: DevicesViewTest
	DevicesViewTest_init(&test)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	other := TestDeviceAccount_add(&test.account, 2_000)
	TestDeviceAccount_remove(&test.account, test.account.first, 2_100)
	DevicesViewTest_learn(&test, 2_100)
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.Removed)
	DevicesViewTest_settle(&test)
	_, canReturn := ui.Automation_findWidget(test.ctx.automation, noticeButton(.AddAgain))
	testing.expect(t, !canReturn, "expected no button")
	_, canAdd := ui.Automation_findWidget(test.ctx.automation, ui.idOf("devices-add"))
	testing.expect(t, !canAdd, "expected no computer added from here")
	for index in 0 ..< 2 {
		removeID := ui.idOf("devices-remove", index)
		_, canRemove := ui.Automation_findWidget(test.ctx.automation, removeID)
		testing.expect(t, !canRemove, "expected no computer removed from here")
	}

	// The other one was removed as well, on this one before it heard of that.
	for &device in test.account.devices {
		device.removedAt = device.deviceKey == other.key ? 2_050 : 0
	}
	DevicesViewTest_learn(&test, 2_200)
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.Returnable)
	DevicesViewTest_click(t, &test, noticeButton(.AddAgain))
	testing.expect_value(t, State_ownDeviceStanding(state), OwnDeviceStanding.Active)
	testing.expect(t, DevicesViewTest_shows(&test, DEVICES_RETURNED_TEXT), "expected it said")
	_, canAdd = ui.Automation_findWidget(test.ctx.automation, ui.idOf("devices-add"))
	testing.expect(t, canAdd, "expected the button back")
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.None)
}
