package client

import "core:strings"
import "core:testing"
import "ui"

// What the window asks after a computer was lost (view_lost.odin, lost_window.odin), as it is drawn
// and clicked. The rooms are those of room_net_test.odin.

@(private = "file")
SERVER :: ROOM_CHAIN_TEST_SERVER
@(private = "file")
ROOM :: ROOM_CHAIN_TEST_ROOM
@(private = "file")
BOB :: ROOM_CHAIN_TEST_BOB
@(private = "file")
CAROL :: ROOM_CHAIN_TEST_CAROL

@(private = "file")
hasWidget :: proc(test: ^DevicesViewTest, id: ui.ID) -> bool {
	DevicesViewTest_settle(test)
	_, found := ui.Automation_findWidget(test.ctx.automation, id)
	return found
}

@(private = "file")
expectShown :: proc(
	t: ^testing.T,
	test: ^DevicesViewTest,
	text: string,
	loc := #caller_location,
) {
	DevicesViewTest_settle(test)
	testing.expectf(t, DevicesViewTest_shows(test, text), "expected %q", text, loc = loc)
}

// Alice's stolen laptop let Carol in. The notice leads to the page that says so, and there she
// takes Carol out. The server does not do it, so the room offers to write to the others and to let
// her stay after all.
@(test)
testWhatALostComputerDidIsAskedInTheWindow :: proc(t: ^testing.T) {
	testHoldLock(t, &directMessageSendBridgeTestMutex, proc() {
		directMessageSendBridgeTestReset()
		directMessageSendBridge = ClientServerTransport_sendDirectMessage
	})
	directMessageSendBridge = directMessageSendBridgeTestStub
	directMessageSendBridgeTestReturnValue = true
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	test: DevicesViewTest
	DevicesViewTest_init(&test)
	defer DevicesViewTest_destroy(&test)
	desktop := &net.computers[.Desktop]
	desktop.selected_server_id = SERVER
	desktop.selected_channel_id = ROOM
	Config_knowDevice(&desktop.config, net.laptop.key)
	State_nameDevice(desktop, net.laptop.key, "Laptop")
	desktop.config.passphrase_ask_after = max(i64)
	test.other = desktop
	roomNetChange(&net, .Desktop, .Remove, CAROL)
	roomNetChange(&net, .Laptop, .Add, CAROL)
	testing.expect_value(t, State_ownDeviceNotice(desktop).kind, OwnDeviceNoticeKind.None)
	expectWaits(t, desktop, false)
	roomNetLose(&net, .Desktop, net.laptop)
	State_roomLogsTick(desktop)
	expectWaits(t, desktop, true)

	// The notice, and the page behind it.
	expectShown(t, &test, "Laptop, which was lost, changed who can read #secret.")
	DevicesViewTest_click(t, &test, ui.idOf("device-notice", int(OwnDeviceAnswer.ShowLost)))
	testing.expect_value(t, desktop.devices.page, DevicesPage.Lost)
	expectShown(t, &test, "added User 53 to #secret on ")
	expectShown(t, &test, DEVICES_LOST_ROOMS_TEXT) // what a click does at once, before the click
	testing.expect(t, !hasWidget(&test, ui.idOf("lost-all")), "expected no button for one")
	testing.expect(t, !hasWidget(&test, ui.idOf("lost-tell", 0)), "expected nobody to tell yet")
	DevicesViewTest_click(t, &test, ui.idOf("lost-undo", 0))
	testing.expect_value(t, len(roomChainTestAppended), 1)
	expectShown(t, &test, "HayChat is undoing this.")
	// Nothing is asked about the rooms any more, only for a passphrase: a computer was lost.
	testing.expect_value(t, State_ownDeviceNotice(desktop).kind, OwnDeviceNoticeKind.Protect)
	// The same answer again is none.
	before := desktop.ownDevices.lostRevision
	DevicesViewTest_click(t, &test, ui.idOf("lost-undo", 0))
	testing.expect_value(t, desktop.ownDevices.lostRevision, before)
	DevicesViewTest_click(t, &test, ui.idOf("lost-back"))
	testing.expect_value(t, desktop.devices.page, DevicesPage.List)
	testing.expect(t, hasWidget(&test, ui.idOf("devices-lost")), "expected a way back to it")
	State_closeSettings(desktop)

	// Above the room, after a minute.
	test.stripRoomID = ROOM
	expectShown(t, &test, "HayChat is about to remove User 53 from #secret.")
	stay := ui.idOf("room-lost", int(RoomLostAction.Stay))
	tell := ui.idOf("room-lost", int(RoomLostAction.Tell))
	testing.expect(t, hasWidget(&test, stay) && !hasWidget(&test, tell), "expected one button")
	desktop.e2eeNowOverrideMS += ROOM_UNDO_NOTE_MS
	State_roomLogsTick(desktop)
	expectShown(t, &test, "The server does not remove User 53 from #secret.")
	expectShown(t, &test, "Let User 53 stay")
	expectShown(t, &test, "Write to the other member…")

	// In a small window the second button goes below the first, and none is cut off.
	wide: [2]ui.Rect
	wide[0], _ = ui.Automation_findWidget(test.ctx.automation, stay)
	wide[1], _ = ui.Automation_findWidget(test.ctx.automation, tell)
	testing.expect(t, wide[0].y == wide[1].y, "expected both in one row")
	test.stripW = 360
	expectShown(t, &test, "Write to the other member…")
	first, _ := ui.Automation_findWidget(test.ctx.automation, stay)
	second, _ := ui.Automation_findWidget(test.ctx.automation, tell)
	testing.expect(t, first.w == wide[0].w && second.w == wide[1].w, "expected both whole")
	testing.expect(t, second.y >= first.y + first.h, "expected the second below the first")
	test.stripW = 0

	// What the members get can be changed, and Enter alone does not send it.
	DevicesViewTest_click(t, &test, tell)
	testing.expect_value(t, desktop.devices.page, DevicesPage.Tell)
	expectShown(t, &test, "Write to the members of #secret")
	text := string(desktop.devices.message[:])
	testing.expect(t, strings.contains(text, "let User 53 into #secret"), text)
	clear(&desktop.devices.message)
	sent := directMessageSendBridgeTestCount
	DevicesViewTest_click(t, &test, ui.idOf("tell-send"))
	expectShown(t, &test, "Write something first.")
	append(&desktop.devices.message, "Carol is not my friend.")
	DevicesViewTest_click(t, &test, ui.idOf("tell-send"))
	testing.expect_value(t, directMessageSendBridgeTestCount, sent + 1)
	testing.expect_value(t, desktop.devices.page, DevicesPage.Lost)
	expectShown(t, &test, DEVICES_TOLD_ALL_TEXT)
	State_closeSettings(desktop)

	// And after all she may stay.
	DevicesViewTest_click(t, &test, stay)
	testing.expect(t, !State_roomLostHolds(desktop, SERVER, ROOM), "expected the room to go on")
	expectWaits(t, desktop, false)
	testing.expect(t, !hasWidget(&test, stay), "expected the strip gone")
	testing.expect_value(t, State_ownDeviceNotice(desktop).kind, OwnDeviceNoticeKind.Protect)
}

// Whether the message box of the room and the voice bar say that this computer sends nothing there.
@(private = "file")
expectWaits :: proc(t: ^testing.T, state: ^State, waits: bool, loc := #caller_location) {
	selected := state.selected_channel_id
	state.selected_channel_id = ROOM
	defer state.selected_channel_id = selected
	view := buildRoomView(state)
	testing.expect(t, view.hasSelectedRoom && view.allowsChat, "expected a message box", loc = loc)
	testing.expect_value(t, view.waits, waits, loc)

	voice := &state.voice
	voice.status, voice.serverID, voice.roomID, voice.encrypted = .Joined, SERVER, ROOM, true
	defer voice.status, voice.serverID, voice.roomID, voice.encrypted = .Idle, 0, 0, false
	bar := buildVoiceBarView(state)
	said := strings.contains(bar.note, VOICE_ROOM_WAITS_NOTE)
	testing.expectf(t, said == waits, "got the note %q", bar.note, loc = loc)
	testing.expect(t, strings.contains(bar.note, VOICE_E2EE_ENCRYPTED_NOTE), bar.note, loc = loc)
}

// Several questions have one button for all of them, and a button in the room that leads to them.
@(test)
testAllThatALostComputerDidMayStay :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	test: DevicesViewTest
	DevicesViewTest_init(&test)
	defer DevicesViewTest_destroy(&test)
	desktop := &net.computers[.Desktop]
	desktop.selected_server_id = SERVER
	desktop.config.passphrase_ask_after = max(i64)
	Config_knowDevice(&desktop.config, net.laptop.key)
	test.other = desktop
	roomNetChange(&net, .Desktop, .Remove, CAROL)
	roomNetChange(&net, .Laptop, .Add, CAROL)
	roomNetChange(&net, .Laptop, .AddManager, BOB)
	roomNetLose(&net, .Desktop, net.laptop)
	test.stripRoomID = ROOM
	expectShown(t, &test, "did 2 things in this room")
	DevicesViewTest_click(t, &test, ui.idOf("room-lost", int(RoomLostAction.Show)))
	expectShown(t, &test, "made User 52 a manager of #secret")
	expectShown(t, &test, "Take the role away")
	DevicesViewTest_click(t, &test, ui.idOf("lost-all"))
	testing.expect(t, !State_roomLostHolds(desktop, SERVER, ROOM), "expected the room to go on")
	expectShown(t, &test, "You said that this may stay.")
	testing.expect(t, !hasWidget(&test, ui.idOf("lost-all")), "expected nothing left to answer")
	// Each of them can still go.
	DevicesViewTest_click(t, &test, ui.idOf("lost-undo", 1))
	testing.expect(t, State_roomLostHolds(desktop, SERVER, ROOM), "expected the change noticed")
}

// Which contacts have to be compared again stands in the notice and on the page, until the user has
// read it or compared the numbers.
@(test)
testContactsToCompareAgain :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	test: DevicesViewTest
	DevicesViewTest_init(&test)
	defer DevicesViewTest_destroy(&test)
	desktop := &net.computers[.Desktop]
	desktop.selected_server_id = SERVER
	desktop.config.passphrase_ask_after = max(i64)
	Config_knowDevice(&desktop.config, net.laptop.key)
	test.other = desktop
	roomNetLose(&net, .Desktop, net.laptop)
	store := &State_e2eeOfServerKey(desktop, net.serverKey).store
	for userID in ([?]int{BOB, CAROL}) {
		append(
			&store.takenBack,
			KeyStoreTakenBack{userID = userID, deviceKey = net.laptop.key, at = 5, mark = true},
		)
	}
	store.takenBack[1].key = true
	State_contactPin(desktop, SERVER, CAROL).restoredFrom = 5
	expectShown(t, &test, "had marked 2 contacts as verified")
	DevicesViewTest_click(t, &test, ui.idOf("device-notice", int(OwnDeviceAnswer.ShowLost)))
	expectShown(t, &test, "had marked User 52 as verified. Compare the numbers again.")
	DevicesViewTest_click(t, &test, ui.idOf("lost-compare", 0))
	testing.expect(
		t,
		desktop.verifyDialog.open && desktop.verifyDialog.userID == BOB,
		"expected the numbers of bob",
	)
	State_verifyDialogMarkVerified(desktop)
	State_closeVerifyDialog(desktop)
	marks := buildLostMarks(desktop)
	testing.expectf(t, len(marks) == 1 && marks[0].userID == CAROL, "expected carol, got %v", marks)
	DevicesViewTest_click(t, &test, ui.idOf("lost-read", 0))
	expectShown(t, &test, DEVICES_LOST_NOTHING_TEXT)
	testing.expect_value(t, State_ownDeviceNotice(desktop).kind, OwnDeviceNoticeKind.Protect)
	// The conversation goes on saying where the key came from.
	note := contactRestoredNote(desktop, SERVER, CAROL, "Carol")
	testing.expect(t, strings.contains(note, "only from a computer without a name, which was lost."), note)
	testing.expect_value(t, tellMembersText(6), "Write to the 6 members…")
}
